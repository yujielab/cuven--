// 没有中文字幕的综艺，翻成中文的那条（ExternalGloss）：样片只有英文字幕，翻译去问一个假的服务。
// 由 tests/external.mjs 叫；EXTERNAL_ONLY=gloss 只跑这一组
import fs from 'node:fs';
import http from 'node:http';

export async function gloss({ App, Dav, ok, sh, at, get, cues, media_, srt, VX }) {
  const app = new App();
  // 每两秒一句，正好压着分段的边。第 5 句两个人各说一句，第 8 句只有音效
  const say = Array.from({ length: 70 }, (_, i) => [i * 2 + 0.3, i * 2 + 2.1, i === 5 ? '- Ready?\n- Never.' : i === 8 ? '[LAUGHTER]' : `This is line number ${i + 1}`]);
  fs.writeFileSync(at('gl.en.srt'), srt(say)); fs.writeFileSync(at('gl.zh.srt'), srt(say.map(([a, b], i) => [a, b, `第 ${i + 1} 句：这是说话的内容`])));
  const src = ['-hide_banner', '-loglevel', 'error', '-y', '-f', 'lavfi', '-i', 'testsrc2=size=320x180:rate=24', '-f', 'lavfi', '-i', 'sine=440:sample_rate=48000'];
  const enc = ['-t', '142', '-c:v', 'libx264', '-preset', 'ultrafast', '-pix_fmt', 'yuv420p', '-g', '48', '-c:a', 'aac'];
  const made = await Promise.all([
    sh('ffmpeg', [...src, '-i', at('gl.en.srt'), ...enc, '-map', '0:v', '-map', '1:a', '-map', '2:s', '-c:s', 'srt', '-metadata:s:a:0', 'language=eng', '-metadata:s:s:0', 'language=eng', at('gl-raw.mkv')]),
    sh('ffmpeg', [...src, ...enc, '-metadata:s:a:0', 'language=eng', at('gl.mp4')]),
  ]);
  const m = made.find(r => r.code) ?? await sh('mkvmerge', ['-q', '-o', at('gl.mkv'), at('gl-raw.mkv')]), n = m.code ? m : await sh('mkvmerge', ['-q', '-o', at('gl-bare.mkv'), '-S', at('gl-raw.mkv')]);
  if (m.code === 'ENOENT') { app.end(); return; }
  ok(m.code === 0 && n.code === 0, '翻字幕：样片做得出来', [m.err, m.out, n.out]);

  // 假的翻译服务。draft、final 各等多久、回什么，测试里随便改
  const w = { asks: [], draft: 0, final: 0, mode: 'ok', most: 0, now: 0, turn: 0 };
  const said = (l, how) => (l === '' ? '' : l.startsWith('- ') ? `- ${how}准备好了？ - ${how}没有。` : `${how}${/\d+/.exec(l)?.[0] ?? l}`);
  const service = http.createServer(async (q, r) => {
    let t = '';
    for await (const d of q) t += d;
    const b = JSON.parse(t), J = (v, code = 200) => { r.writeHead(code, { 'Content-Type': 'application/json' }); r.end(JSON.stringify(v)); };
    // 前一回打开的还在问：不算进这一回
    if (q.url !== `/${w.turn}`) return J({ error: 'gone' }, 410);
    w.asks.push(b);
    w.most = Math.max(w.most, ++w.now);
    r.on('close', () => { w.now--; });
    const key = 'k' + b.lines[0].replace(/\D/g, '');
    if (w.mode === 'down') return J({ error: 'internal' }, 500);
    if (w.mode === 'over') return J({ key, state: 'none', why: 'too_many', wait: 900, last: true }, 429);
    if (w.mode === 'hang') return;
    await new Promise(z => setTimeout(z, b.want === 'draft' ? w.draft : w.final));
    if (w.mode === 'drafts') return J({ key, state: 'draft', lines: b.lines.map(l => said(l, '直译')), last: b.want === 'final', wait: 3600 });
    // 定稿里有一句没译成（null）、一句说是不用译
    if (b.want === 'draft') return J({ key, state: 'draft', lines: b.lines.map(l => said(l, '直译')), wait: 1 });
    J({ key, state: 'final', lines: b.lines.map(l => (/ 12$/.test(l) ? null : / 13$/.test(l) ? '' : said(l, '定稿'))) });
  });
  await new Promise(z => service.listen(0, '127.0.0.1', z));
  const base = `http://127.0.0.1:${service.address().port}`, reset = o => { Object.assign(w, { asks: [], draft: 0, final: 0, mode: 'ok', most: 0, now: 0, turn: w.turn + 1 }, o); };
  const dav = await new Dav({ 'en.mkv': at('gl.mkv'), 'bare.mkv': at('gl-bare.mkv'), 'en.srt': at('gl.en.srt'), 'zh.srt': at('gl.zh.srt'), 'film.mp4': at('gl.mp4') }, { auth: 'none' }).listen();
  const D = dav.address, menu = async u => media_((await get(u)).text), names = l => l.map(s => `${s.LANGUAGE} ${s.NAME} ${s.DEFAULT}`).join();
  const sub = (f, lang) => ({ url: `${D}/${f}`, ext: 'srt', lang }), G = (o = {}) => ({ url: `${base}/${w.turn}`, tmdb: 77, spoken: 'en', rules: { calm: 0.15, patience: 1.2, lead: 240 }, ...o });
  const open = async o => { const r = await app.ask('raw', o); return { r, l: r.error ? [] : await menu(r.url) }; };
  const read = async (o, i = 0) => (await cues(new URL(o.l[i].URI, o.r.url).href)).cues;
  const text = c => c.map(x => x[2]);

  // 影片里只有英文：多一条中文，默认开着
  reset();
  let o = await open({ url: D + '/en.mkv', gloss: G() });
  ok(names(o.l) === 'zh-Hans 简体中文-(智能) YES,en 英语 NO', '翻字幕：排在最前，默认开着', o.r.error ?? o.l);
  await new Promise(z => setTimeout(z, 400));
  const a0 = w.asks[0] ?? {};
  ok(a0.want === 'draft' && a0.show === 77 && a0.lang === 'en' && a0.lines[0] === 'This is line number 1' && a0.lines.length === 32 && a0.lines[5] === '- Ready? - Never.' && a0.lines[8] === '',
    '翻字幕：一打开就先翻着；32 句一批，只有音效的空着', a0);
  ok(w.asks.every(a => a.lines[0] === 'This is line number 1'), '翻字幕：还没在放，后面的先不去服务器读', w.asks.map(a => a.lines[0]));
  let c = await read(o);
  ok(c.length === 68 && c.every(x => say.some(s => Math.abs(s[0] - x[0]) < 0.01 && Math.abs(s[1] - x[1]) < 0.01)), '翻字幕：时间和原文一样，只有音效的那句没有了', c.length);
  ok(c[0][2] === '定稿1' && c[5][2] === '- 定稿准备好了？\n- 定稿没有。' && text(c).includes('直译12') && !text(c).some(t => /13$/.test(t)) && !text(c).some(t => /line/.test(t)), '翻字幕：放定稿；没译成的那句用直译，说不用译的没有', text(c).slice(0, 14));
  ok(w.asks.length === 6 && w.asks.filter(a => a.want === 'final').length === 3 && w.most <= 3, '翻字幕：70 句三批，每批问两次；同时最多三批', w.asks.map(a => a.want));
  ok(w.asks.some(a => a.prev === 'k1') && w.asks.every(a => a.heard === false), '翻字幕：后一批带着前一批的编号', w.asks.map(a => a.prev));
  ok(!JSON.stringify(w.asks).includes('en.mkv') && !JSON.stringify(w.asks).includes(D), '翻字幕：文件名、地址不发');
  c = await read(o);
  ok(w.asks.length === 6 && c.length === 68, '翻字幕：往回拖，不用再问');

  // 定稿来得慢：先放直译；过一会儿再要就是定稿
  reset({ final: 900 });
  o = await open({ url: D + '/en.mkv', gloss: G() });
  const first = async () => (await get(new URL('z0/0.vtt', o.r.url).href)).text, t0 = Date.now(), one = await first(), took = Date.now() - t0;
  ok(/直译1/.test(one) && !/定稿/.test(one) && took < 1000, '翻字幕：定稿还没来，先放直译，不拖着', [took, one.slice(0, 200)]);
  await new Promise(z => setTimeout(z, 1300));
  ok(/定稿1\n/.test(await first()), '翻字幕：过一会儿就是定稿');

  // 服务连不上：放原文；不带音效那句
  reset({ mode: 'down' });
  o = await open({ url: D + '/en.mkv', gloss: G() });
  c = /-->/.test(await first()) ? await first() : '';
  ok(/This is line number 1\n/.test(c), '翻字幕：服务坏了，放原文', c.slice(0, 200));
  reset({ mode: 'hang' });
  o = await open({ url: D + '/en.mkv', gloss: G() });
  const t1 = Date.now(), h = await first(), spent = Date.now() - t1;
  ok(/This is line number 1\n/.test(h) && spent < 2500, '翻字幕：一直不回话，等一会儿就放原文，不拖住画面', spent);

  // 今天翻得太多了：不再问
  reset({ mode: 'over' });
  o = await open({ url: D + '/en.mkv', gloss: G() });
  await first(); await read(o);
  ok(w.asks.length <= 3, '翻字幕：说今天不能再翻了，后面几批也不去问', w.asks.length);
  // 只有直译（额度用完）：直译就是最后的
  reset({ mode: 'drafts' });
  o = await open({ url: D + '/en.mkv', gloss: G() });
  c = await read(o);
  ok(text(c)[0] === '直译1' && w.asks.length === 6, '翻字幕：不会有更好的了，直译就算数', w.asks.length);

  // 有中文的、不是综艺的（没有 gloss）：和原来一样
  reset();
  o = await open({ url: D + '/en.mkv', subtitles: [sub('zh.srt', 'zh-Hans')], gloss: G() });
  ok(!names(o.l).includes('智能') && names(o.l).includes('zh-Hans 简体中文 YES') && w.asks.length === 0, '翻字幕：旁边有中文的不翻', names(o.l));
  o = await open({ url: D + '/en.mkv' });
  ok(names(o.l) === 'en 英语 NO' && w.asks.length === 0, '翻字幕：不是综艺的和原来一样', names(o.l));

  // 字幕在旁边
  o = await open({ url: D + '/bare.mkv', subtitles: [sub('en.srt', 'en')], gloss: G() });
  c = await read(o);
  ok(names(o.l).startsWith('zh-Hans 简体中文-(智能) YES') && c.length === 68 && c[0][2] === '定稿1', '翻字幕：旁边的英文字幕', [names(o.l), c.length]);
  // 选了不要字幕的：没人选它就不去翻
  reset();
  o = await open({ url: D + '/en.mkv', gloss: G({ early: false }) });
  await new Promise(z => setTimeout(z, 300));
  ok(w.asks.length === 0 && (await read(o)).length === 68 && w.asks.length > 0, '翻字幕：平常不开字幕的，选了才翻');

  // 从中间接着放：先翻那儿的
  reset();
  o = await app.ask('raw', { url: D + '/en.mkv', gloss: G({ rules: { calm: 0.15, patience: 1.2, lead: 10 } }) });
  await get(o.url + '?t=100');
  await new Promise(z => setTimeout(z, 300));
  const at100 = w.asks.map(a => a.lines[0]);
  ok(at100.includes('This is line number 33') && !at100.includes('This is line number 1'), '翻字幕：从断点那儿翻起', at100);

  // 翻好的存在本机：再打开不用问；没有网时翻过的才列
  reset();
  const keep = at('gl-keep');
  fs.rmSync(keep, { recursive: true, force: true });
  o = await open({ url: D + '/en.mkv', gloss: G({ keep, online: false }) });
  ok(!names(o.l).includes('智能'), '翻字幕：没有网、没翻过的不列', names(o.l));
  o = await open({ url: D + '/en.mkv', gloss: G({ keep }) });
  await read(o); await new Promise(z => setTimeout(z, 1900));
  reset();
  o = await open({ url: D + '/en.mkv', gloss: G({ keep, online: false }) });
  c = await read(o);
  ok(names(o.l).startsWith('zh-Hans 简体中文-(智能) YES') && c.length === 68 && c[0][2] === '定稿1' && w.asks.length === 0, '翻字幕：翻过的没有网也放得出来，不再问', [names(o.l), c.length, w.asks.length]);

  // MP4：由引擎拆成分段放
  if (VX) {
    reset();
    o = await open({ url: D + '/film.mp4', subtitles: [sub('en.srt', 'en')], gloss: G() });
    c = o.l.length ? await read(o) : [];
    ok(o.r.engine === true && names(o.l).startsWith('zh-Hans 简体中文-(智能) YES') && c.length === 68 && c[0][2] === '定稿1', '翻字幕：MP4 改走引擎', [o.r.how, names(o.l), c.length]);
    o = await app.ask('raw', { url: D + '/film.mp4', subtitles: [sub('zh.srt', 'zh-Hans')], gloss: G() });
    ok(o.how === 'file', '翻字幕：有中文的 MP4 照旧原样放', o.how);
  }
  app.end(); dav.close(); service.close(); service.closeAllConnections();
}
