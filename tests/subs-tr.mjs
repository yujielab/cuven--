// v25.13：在线字幕只有英文的片子，App 在设备上翻好的简体中文（/api/subs/tr）。
// 只用仓库里现成的 samples/still_hevc.mkv（40 秒），不用先跑 make-samples.sh：node tests/subs-tr.mjs
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import * as H from './harness.mjs';

let pass = 0, fail = 0;
const ok = (c, n, x) => { if (c) pass++; else { fail++; console.log('✗', n, x !== undefined ? JSON.stringify(x).slice(0, 600) : ''); } };
const settle = async () => { while (H.pending.length) await Promise.all(H.pending.splice(0)); };
const S = f => path.join(H.SAMPLES, f);
/* OpenSubtitles 的文件哈希（独立实现） */
const mh = f => {
  const b = fs.readFileSync(S(f));
  let h = BigInt(b.length);
  for (const part of [b.subarray(0, 65536), b.subarray(b.length - 65536)]) for (let i = 0; i < 65536; i += 8) h += part.readBigUInt64LE(i);
  return (h & 0xFFFFFFFFFFFFFFFFn).toString(16).padStart(16, '0');
};
const tc = t => { const ms = Math.round(t * 1000); const p = (v, n = 2) => String(v).padStart(n, '0'); return `${p(Math.floor(ms / 3600000))}:${p(Math.floor(ms / 60000) % 60)}:${p(Math.floor(ms / 1000) % 60)},${p(ms % 1000, 3)}`; };
const N = 24;
const SRT = Array.from({ length: N }, (_, i) => `${i + 1}\n${tc(0.5 + i * 1.5)} --> ${tc(1.6 + i * 1.5)}\nLine ${i + 1} <i>here</i>\n`).join('\n');

H.env.OPENSUBTITLES_API_KEY = 'test-key'; H.env.OPENSUBTITLES_USERNAME = 'u'; H.env.OPENSUBTITLES_PASSWORD = 'p';
const exp = Math.floor(Date.now() / 1000) + 3600;
const cookie = `auth=${exp}.${crypto.createHmac('sha256', H.SECRET).update(`sess|${exp}`).digest('hex')}`;
const F = 'still_hevc.mkv', P = '/Movies/' + F, q = '/api/subs/tr?path=' + encodeURIComponent(P);
H.os.subs = [{ id: 80, file_id: 1080, language: 'en', moviehash: mh(F), downloads: 10 }];
H.os.files = { 1080: { text: SRT } };
const get = async u => (await H.call(u, 'GET', { Cookie: cookie })).json();
const post = async (b, raw) => {
  const r = await H.worker.fetch(new Request('https://w.test' + q, { method: 'POST', headers: { Cookie: cookie, 'Content-Type': 'application/json' },
    body: raw != null ? raw : JSON.stringify(b) }), H.env, H.ctx);
  return [r.status, await r.json()];
};
const master = async () => (await (await H.call(`/hls/${H.token(P)}/master.m3u8`)).text());
const subLine = (m, re) => m.split('\n').find(l => l.startsWith('#EXT-X-MEDIA:TYPE=SUBTITLES') && re.test(l)) || '';

// 还没查过在线字幕：不要翻译
let g = await get(q);
ok(g.need === 0 && g.have === 0 && g.wait === 1, '还没有在线字幕的记录：GET /api/subs/tr 不要翻译、过一会儿再问（wait）', g);

// 片子一条字幕都没有、OpenSubtitles 只有英文：在线那条是英文
let lst = await get('/api/subs?path=' + encodeURIComponent(P));
await settle();
lst = await get('/api/subs?path=' + encodeURIComponent(P));
const en = (lst.subs || []).find(x => x.online);
ok(en && en.srclang === 'en', '在线那条是英文（OpenSubtitles 上只有英文）', lst.subs);

g = await get(q);
ok(g.need === 1 && g.from === '1080' && g.to === 'zh-Hans' && Array.isArray(g.lines) && g.lines.length === N && /^Line 1\b/.test(g.lines[0]),
  `GET /api/subs/tr：要翻译，给 ${g.lines && g.lines.length} 句英文原句和来源`, g.need);

let m = await master();
ok(/o0\.m3u8/.test(m) && !/o1\.m3u8/.test(m), '还没有译文：主列表只有英文那条');

const zh = i => `第${i + 1}句，翻好的中文`;
let [st, j] = await post({ from: '1080', lines: g.lines.slice(1).map((_, i) => zh(i)) });
ok(st === 400 && /条数不对/.test(j.error), '条数和原文对不上 → 400', [st, j]);
[st, j] = await post({ from: '1080', lines: g.lines.map(x => x) });
ok(st === 422, '传回来的大多不是中文 → 422，不存', [st, j]);
[st, j] = await post({ from: '1080', lines: g.lines.map((_, i) => i < N / 2 ? '' : zh(i)) });
ok(st === 422, '空的太多 → 422，不存', [st, j]);
[st, j] = await post({ from: '999', lines: g.lines.map((_, i) => zh(i)) });
ok(st === 409 && j.stale === 1, '来源对不上（在线字幕换过了）→ 409 stale', [st, j]);
[st, j] = await post(null, 'not json');
ok(st === 400, '请求体不是 JSON → 400', [st, j]);
[st, j] = await post(null, 'x'.repeat(1_300_000));
ok(st === 413, '太大 → 413', [st, j]);

const lines = g.lines.map((_, i) => i === 3 ? '<b>坏</b>标签 --> 箭头\u0007' : i === 4 ? '一\n二\n三' : zh(i));
[st, j] = await post({ from: '1080', lines });
ok(st === 200 && j.ok === 1 && j.n === N, '译文对得上 → 存下', [st, j]);
g = await get(q);
ok(g.need === 0 && g.have === 1 && !g.wait, '存好以后不再要翻译', g);
[st, j] = await post({ from: '1080', lines: g.lines ? g.lines : lines.map((_, i) => `别人的第${i + 1}句`) });
ok(st === 200 && j.kept === 1, '已经有同一来源的译文：不覆盖（先到先得）', [st, j]);

m = await master();
const o0 = subLine(m, /o0\.m3u8/), o1 = subLine(m, /o1\.m3u8/);
ok(/LANGUAGE="zh-Hans"/.test(o1) && /NAME="简体中文-\(翻译\)"/.test(o1) && /DEFAULT=YES/.test(o1) && /DEFAULT=NO/.test(o0) && /LANGUAGE="en"/.test(o0),
  '主列表多一条「简体中文-(翻译)」，没有自带中文时默认打开它（英文那条还在、不默认）', { o0, o1 });
const idh = /\n([^/\n]+)\/v\.m3u8/.exec(m)[1];
const pl = await (await H.call(`/hls/${H.token(P)}/${idh}/o1.m3u8`)).text();
const nseg = (pl.match(/\.vtt/g) || []).length;
let segs = '', segsEn = '';
for (let k = 0; k < nseg; k++) {
  segs += await (await H.call(`/hls/${H.token(P)}/${idh}/o1/${k}.vtt`)).text();
  segsEn += await (await H.call(`/hls/${H.token(P)}/${idh}/o0/${k}.vtt`)).text();
}
ok(nseg > 0 && segs.includes('第1句，翻好的中文') && !/Line \d/.test(segs) && /Line 1/.test(segsEn), `o1 的 ${nseg} 段是中文，o0 照旧是英文`);
const cueTimes = t => [...t.matchAll(/(\d+:\d+:\d+\.\d+) --> /g)].map(x => x[1]);
ok(JSON.stringify(cueTimes(segs).slice(0, 5)) === JSON.stringify(cueTimes(segsEn).slice(0, 5)), 'o1 的时间轴照搬英文那条', { zh: cueTimes(segs).slice(0, 5), en: cueTimes(segsEn).slice(0, 5) });

lst = await get('/api/subs?path=' + encodeURIComponent(P));
const t0 = (lst.subs || [])[0] || {};
ok(t0.translated === true && t0.srclang === 'zh-Hans' && /tr=1/.test(t0.url) && (lst.subs || []).some(x => x.online && x.srclang === 'en'),
  '直连的 /api/subs：中文那条排最前，英文那条还在', lst.subs);
const full = await (await H.call(t0.url || '/x', 'GET', { Cookie: cookie })).text();
const blocks = full.split('\n\n').filter(b => /-->/.test(b));
ok(full.includes('第1句，翻好的中文') && !/<b>|\u0007/.test(full) && full.includes('标签 → 箭头') && full.includes('一\n二') && !full.includes('三')
   && blocks.length === N, `直连整份中文 VTT：去掉标签、控制字符，正文里的箭头换掉，最多两行（${blocks.length} 条）`, full.slice(0, 400));

// 在线那条本来就是中文：不要翻译，POST 409
H.os.subs = []; H.os.files = {};
const F2 = 'two-video-one.mp4';
if (fs.existsSync(S(F2))) {
  const q2 = '/api/subs/tr?path=' + encodeURIComponent('/Movies/' + F2);
  const g2 = await get(q2);
  ok(g2.need === 0, '没有英文在线字幕的片子：不要翻译', g2);
}

console.log(fail ? `✗ 翻译字幕：${pass} 项通过，${fail} 项失败` : `✓ 翻译字幕 ${pass} 项全部通过`);
process.exit(fail ? 1 : 0);
