// v25.14：在线那条只找到英文的片子，3 天后再去 OpenSubtitles 找一次中文（不翻译）。
// 只用仓库里现成的 samples/still_hevc.mkv：node tests/subs-zh-recheck.mjs
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import * as H from './harness.mjs';

let pass = 0, fail = 0;
const ok = (c, n, x) => { if (c) pass++; else { fail++; console.log('✗', n, x !== undefined ? JSON.stringify(x).slice(0, 500) : ''); } };
const settle = async () => { while (H.pending.length) await Promise.all(H.pending.splice(0)); };
const S = f => path.join(H.SAMPLES, f);
const mh = f => {
  const b = fs.readFileSync(S(f));
  let h = BigInt(b.length);
  for (const part of [b.subarray(0, 65536), b.subarray(b.length - 65536)]) for (let i = 0; i < 65536; i += 8) h += part.readBigUInt64LE(i);
  return (h & 0xFFFFFFFFFFFFFFFFn).toString(16).padStart(16, '0');
};
const tc = t => { const ms = Math.round(t * 1000); const p = (v, n = 2) => String(v).padStart(n, '0'); return `${p(Math.floor(ms / 3600000))}:${p(Math.floor(ms / 60000) % 60)}:${p(Math.floor(ms / 1000) % 60)},${p(ms % 1000, 3)}`; };
const srt = txt => Array.from({ length: 20 }, (_, i) => `${i + 1}\n${tc(0.5 + i * 1.5)} --> ${tc(1.6 + i * 1.5)}\n${txt(i)}\n`).join('\n');

/* 假时钟：Worker 里的 Date.now 跟着拨 */
const realNow = Date.now;
let OFF = 0;
Date.now = () => realNow() + OFF;
const DAY = 86400e3;

H.env.OPENSUBTITLES_API_KEY = 'test-key'; H.env.OPENSUBTITLES_USERNAME = 'u'; H.env.OPENSUBTITLES_PASSWORD = 'p';
const exp = Math.floor(realNow() / 1000) + 30 * 86400;
const cookie = `auth=${exp}.${crypto.createHmac('sha256', H.SECRET).update(`sess|${exp}`).digest('hex')}`;
const F = 'still_hevc.mkv', P = '/Movies/' + F, hash = mh(F);
const list = async () => ((await (await H.call('/api/subs?path=' + encodeURIComponent(P), 'GET', { Cookie: cookie })).json()).subs || []).find(x => x.online) || null;
const searches = () => H.os.calls.filter(c => c.path === '/subtitles').length;
const downloads = () => H.os.calls.filter(c => c.path === '/download').length;

// OpenSubtitles 上只有英文：在线那条存成英文
H.os.subs = [{ id: 80, file_id: 1080, language: 'en', moviehash: hash, downloads: 10 }];
H.os.files = { 1080: { text: srt(i => `Line ${i + 1}`) } };
await list(); await settle();
let o = await list();
ok(o && o.srclang === 'en', '只有英文：在线那条是英文', o);

// 后来有人传了中文：3 天以内不去找（只花搜索也不白花）
H.os.subs.push({ id: 81, file_id: 1081, language: 'zh-cn', moviehash: hash, downloads: 3 });
H.os.files[1081] = { text: srt(i => `第${i + 1}句简体中文，我们说话没问题`) };
OFF = 2 * DAY;
let s0 = searches();
o = await list(); await settle();
ok(o && o.srclang === 'en' && searches() === s0, '2 天：照旧用英文，不去找中文', { o, searches: searches() - s0 });

// 3 天以后：这一次照旧给英文，后台只找中文，找到了换掉；下一次就是中文
OFF = 4 * DAY;
s0 = searches();
const d0 = downloads();
o = await list();
ok(o && o.srclang === 'en', '过了 3 天：这一次照旧给英文（后台去找中文，不等）', o);
await settle();
const zhSearch = H.os.calls.filter(c => c.path === '/subtitles').slice(-1)[0];
ok(searches() > s0 && zhSearch && !/(^|,)en(,|$)/.test(String((zhSearch.q || {}).languages || zhSearch.languages || '')), '后台那一查只要中文（不带 en）', zhSearch);
o = await list();
ok(o && o.srclang === 'zh-Hans' && downloads() === d0 + 1, '找到了中文：换成中文（简体，下载了 1 次）', { o, dl: downloads() - d0 });
const vtt = o ? await (await H.call(o.url, 'GET', { Cookie: cookie })).text() : '';
ok(vtt.includes('第1句简体中文'), '中文那条的内容是 OpenSubtitles 上的中文字幕（不是翻译的）');

// 另一部只有英文、一直没有中文：找过一次就记下，3 天内不再找；英文那条一直在
H.os.calls.length = 0;
const F2 = 'zh-recheck-copy.mkv';
fs.copyFileSync(S(F), S(F2));
try {
  const P2 = '/Movies/' + F2, h2 = mh(F2);
  H.os.subs = [{ id: 90, file_id: 1090, language: 'en', moviehash: h2, downloads: 10 }];
  H.os.files = { 1090: { text: srt(i => `Other ${i + 1}`) } };
  const list2 = async () => ((await (await H.call('/api/subs?path=' + encodeURIComponent(P2), 'GET', { Cookie: cookie })).json()).subs || []).find(x => x.online) || null;
  await list2(); await settle();
  OFF += 4 * DAY;
  await list2(); await settle();
  const n1 = searches();
  await list2(); await settle();
  o = await list2();
  ok(o && o.srclang === 'en' && searches() === n1, '没有中文：留着英文，记下找过了，3 天内不再找', { o, extra: searches() - n1 });
  OFF += 4 * DAY;
  await list2(); await settle();
  const last = H.os.calls.filter(c => c.path === '/subtitles').slice(n1);
  ok(last.length >= 1 && last.every(c => !/(^|,)en(,|$)/.test(String((c.q || {}).languages || ''))), '再过 3 天：再找一次中文（一次查询按哈希、片名各搜一下，都只要中文）', last.map(c => c.q));
} finally { fs.unlinkSync(S(F2)); }

Date.now = realNow;
console.log(fail ? `✗ 中文重查：${pass} 项通过，${fail} 项失败` : `✓ 中文重查 ${pass} 项全部通过`);
process.exit(fail ? 1 : 0);
