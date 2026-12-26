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
  // 有人说话、没有字幕的：每四秒一阵声音，从第 1 秒响到第 2.5 秒
  made.push(...await Promise.all(['mkv', 'mp4'].map(x => sh('ffmpeg', ['-hide_banner', '-loglevel', 'error', '-y', '-f', 'lavfi', '-i', 'testsrc2=size=320x180:rate=24', '-f', 'lavfi', '-i', "aevalsrc='0.4*sin(2*PI*880*t)*between(mod(t,4),1,2.5)':s=48000", ...enc, '-metadata:s:a:0', 'language=kor', at('gl-talk.' + x)]))));
  const m = made.find(r => r.code) ?? await sh('mkvmerge', ['-q', '-o', at('gl.mkv'), at('gl-raw.mkv')]);
  // 没有字幕的；另带一条中文、只在名字里说了的
  const n = m.code ? m : (await Promise.all([sh('mkvmerge', ['-q', '-o', at('gl-bare.mkv'), '-S', at('gl-raw.mkv')]),
    sh('mkvmerge', ['-q', '--command-line-charset', 'UTF-8', '-o', at('gl-named.mkv'), at('gl-raw.mkv'), '--language', '0:und', '--track-name', '0:简体中文', at('gl.zh.srt')])])).sort((a, b) => b.code - a.code)[0];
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
  const dav = await new Dav({ 'en.mkv': at('gl.mkv'), 'bare.mkv': at('gl-bare.mkv'), 'en.srt': at('gl.en.srt'), 'zh.srt': at('gl.zh.srt'), 'film.mp4': at('gl.mp4'), 'named.mkv': at('gl-named.mkv'), 'raw.mkv': at('gl-raw.mkv'), 'talk.mkv': at('gl-talk.mkv'), 'talk.mp4': at('gl-talk.mp4') }, { auth: 'none' }).listen();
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

  o = await open({ url: D + '/named.mkv', gloss: G() });
  ok(!names(o.l).includes('智能') && w.asks.length === 0, '翻字幕：中文那条没写语言、只在名字里说了的，也是有中文', names(o.l));

  // 定稿还在等着，人拖到了别处：马上去问那儿的，不等原来的让位
  reset({ final: 20_000 });
  o = await open({ url: D + '/en.mkv', gloss: G({ rules: { calm: 0.3, patience: 5, lead: 240, most: 1 } }) });
  const vtt = async (o, k) => { const t = Date.now(), r = await get(new URL(`z0/${k}.vtt`, o.r.url).href); return { text: r.text, code: r.status ?? r.code, took: Date.now() - t }; };
  const list = (await get(new URL(o.l[0].URI, o.r.url).href)).text.match(/^z0.*vtt$/gm) ?? [];
  await vtt(o, 0);
  let far = await vtt(o, list.length - 1);
  ok(/直译(69|70)/.test(far.text) && far.took < 2500, '翻字幕：拖到别处，那儿的马上去问', far);

  // 用户的服务器离得远：不为读整批原文拖住这一段；先放原文，过一会儿就有译文
  reset();
  dav.lag = 400;
  o = await open({ url: D + '/en.mkv', gloss: G({ rules: { calm: 0.3, patience: 1.5, lead: 240 } }) });
  const slow = await vtt(o, 1);
  ok(/This is line number|定稿|直译/.test(slow.text) && slow.took < 4000, '翻字幕：服务器离得远，不拖着', [slow.took, slow.text.slice(0, 160)]);
  dav.lag = 0;
  await new Promise(z => setTimeout(z, 2500));
  ok(/定稿\d/.test((await vtt(o, 1)).text), '翻字幕：过一会儿就是译文');

  // 原文读不到：报错让播放器过会儿再来，不给一份空的
  reset();
  o = await open({ url: D + '/en.mkv', gloss: G({ early: false }) });
  dav.fail = () => 503;
  far = await vtt(o, 5);
  ok(far.code === 503, '翻字幕：原文读不到，叫播放器过会儿再来', far);
  dav.fail = null;
  ok(/定稿/.test((await vtt(o, 5)).text), '翻字幕：服务器好了就有');

  // 打开时在线的中文还没查完：查完有人翻的，就不用机器翻的
  const finder = http.createServer((q, r) => {
    const u = new URL(q.url, 'http://x');
    if (u.pathname.endsWith('/vtt')) { r.writeHead(200); return r.end('WEBVTT\n\n' + say.map(([a, b], i) => { const c = s => new Date(s * 1000).toISOString().slice(11, 23); return `${c(a)} --> ${c(b)}\n人翻的${i + 1}\n`; }).join('\n')); }
    r.writeHead(200, { 'Content-Type': 'application/json' });
    r.end(JSON.stringify(finder.found ? { subs: [{ srclang: 'zh-Hans', label: '简体中文-(智能)', main: true }], pending: false } : { subs: [], pending: true }));
  });
  await new Promise(z => finder.listen(0, '127.0.0.1', z));
  const about = { url: `http://127.0.0.1:${finder.address().port}`, tmdb: 77, season: 1, episode: 2, name: 'x.mkv', duration: 142 };
  reset();
  o = await open({ url: D + '/en.mkv', online: about, gloss: G({ rules: { calm: 0.3, patience: 6, lead: 240 } }) });
  finder.found = true;
  const waited = await vtt(o, 0);
  ok(names(o.l) === 'zh-Hans 简体中文-(智能) YES,en 英语 NO' && /人翻的1\n/.test(waited.text) && w.asks.length === 0, '翻字幕：在线的中文晚几秒查到，放人翻的，一句都不去翻', [names(o.l), waited.text.slice(0, 120), w.asks.length]);
  o = await open({ url: D + '/en.mkv', online: about, gloss: G() });
  const own = o.l.find(x => x.NAME === '简体中文-(智能)');
  ok(own?.DEFAULT === 'YES' && !own.URI.startsWith('z') && /人翻的1\n/.test((await get(new URL(own.URI.replace('.m3u8', '/0.vtt'), o.r.url).href)).text) && w.asks.length === 0, '翻字幕：一打开就查到的，直接是在线那条', names(o.l));
  finder.close(); finder.closeAllConnections();

  // 「是不是综艺」问得慢：不耽误打开，这一次就不翻
  reset();
  const t2 = Date.now();
  o = await open({ url: D + '/en.mkv', gloss: G({ late: 4 }) });
  ok(names(o.l) === 'en 英语 NO' && Date.now() - t2 < 2500, '翻字幕：问得慢的不等', [names(o.l), Date.now() - t2]);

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
  // 旁边那份字幕换过了：时间、句数都一样，也不拿旧的顶
  const other = at('gl.other.srt'), K = { keep, rules: { calm: 0.15, patience: 3 } };
  fs.writeFileSync(other, srt(say.map(([a, b], i) => [a, b, `Other words ${i + 101}`])));
  o = await open({ url: D + '/bare.mkv', subtitles: [sub('en.srt', 'en')], gloss: G(K) });
  await read(o); await new Promise(z => setTimeout(z, 1900));
  dav.files['swap.srt'] = other;
  o = await open({ url: D + '/bare.mkv', subtitles: [sub('swap.srt', 'en')], gloss: G(K) });
  c = await read(o);
  ok(c[0][2] === '定稿101', '翻字幕：换过的字幕重新翻', c[0]);

  // 片子自带、文件里没记每句在哪儿的：跟着视频一段一段拆出来翻
  reset();
  const LV = { live: { size: 12, span: 40, nap: 0.05 }, rules: { calm: 0.3, patience: 4, lead: 240 } };
  /** 像播放器那样：画面跑在前面几段，字幕一段一段跟着要。跨段的合成一条 */
  const watch = async (o, i = 0) => {
    const v = (await get(new URL('v.m3u8', o.r.url).href)).text.match(/^v\/\d+\.\w+$/gm) ?? [], z = (await get(new URL(o.l[i].URI, o.r.url).href)).text.match(/^\w+\/\d+\.vtt$/gm) ?? [], out = [];
    for (let k = 0; k < 4 && k < v.length; k++) await get(new URL(v[k], o.r.url).href);
    for (let k = 0; k < z.length; k++) {
      if (k + 4 < v.length) await get(new URL(v[k + 4], o.r.url).href);
      const t = (await get(new URL(z[k], o.r.url).href)).text;
      for (const m of t.matchAll(/([\d:.]+) --> ([\d:.]+)[^\n]*\n([\s\S]*?)(?=\n\n|\n*$)/g)) { const s = x => x.split(':').reduce((a, b) => a * 60 + +b, 0), c = [s(m[1]), s(m[2]), m[3]]; if (!out.some(x => x[0] === c[0] && x[2] === c[2])) out.push(c); }
    }
    return out.sort((a, b) => a[0] - b[0]);
  };
  o = await open({ url: D + '/raw.mkv', gloss: G(LV) });
  c = o.l.length ? await watch(o) : [];
  const right = c.filter(x => say.some(s => Math.abs(s[0] - x[0]) < 0.01)).length;
  ok(names(o.l).startsWith('zh-Hans 简体中文-(智能) YES') && c.length > 60 && right === c.length && c.every(x => /^(定稿|直译|- )/.test(x[2])), '翻字幕：没记位置的自带字幕，边放边拆边翻', [names(o.l), c.length, right, c.slice(0, 3)]);
  ok(w.asks.every(a => a.lang === 'en' && !a.heard), '翻字幕：这种也不算听写', w.asks.length);

  // 一条字幕都没有：听写。假的听写把一阵声音当一个词，写着它第几秒开口
  if (VX) {
    const at4 = Array.from({ length: 60 }, (_, i) => i * 4 + 1);
    const heard = (l, t) => { const c = l.filter(x => /\d/.test(x[2])); return [c.length, c.filter(x => at4.some(a => Math.abs(a - x[0]) < 0.12 && Math.abs(+/(\d+)/.exec(x[2])[1] / 10 - a) < 0.12)).length, t]; };
    for (const [f, name] of [['talk.mkv', 'MKV'], ['talk.mp4', 'MP4']]) {
      reset();
      const keep = at('gl-heard-' + f);
      fs.rmSync(keep, { recursive: true, force: true });
      const E = { ...LV, ear: 'ko', spoken: 'ko', keep };
      o = await open({ url: `${D}/${f}`, gloss: G({ ...E, ear: undefined }) });
      ok(!names(o.l).includes('智能'), `听写 ${name}：听不懂这种话的不列`, names(o.l));
      o = await open({ url: `${D}/${f}`, gloss: G(E) });
      c = o.l.length ? await watch(o) : [];
      const [n, hit] = heard(c);
      ok(names(o.l) === 'zh-Hans 简体中文-(智能) YES' && n >= 28 && hit === n, `听写 ${name}：没有字幕的听出来再翻，时间对得上`, [names(o.l), o.r.how, n, hit, c.slice(0, 4)]);
      ok(w.asks.length > 0 && w.asks.every(a => a.heard && a.lang === 'ko' && a.lines.every(l => /^말\d+\.$/.test(l))), `听写 ${name}：说清楚是听出来的，发出去的只有字`, w.asks[0]);
      ok(c.every(x => !/말/.test(x[2])), `听写 ${name}：没翻好的不放听出来的原文`, c.slice(0, 3));
      await new Promise(z => setTimeout(z, 1800));
      reset();
      o = await open({ url: `${D}/${f}`, gloss: G({ ...E, online: false }) });
      c = o.l.length ? await read(o) : [];
      ok(c.length >= 20 && w.asks.length === 0, `听写 ${name}：听过翻过的存着，再看不用再听`, [names(o.l), c.length]);
    }
    // 画面上压着中文字幕的：到此为止。看画面要手上有数据：往前多存的那一截打开
    reset();
    await app.ask('ahead', { root: at('gl-spool'), rules: { lead: 1 << 20, part: 1 << 20 }, free: 50e9 });
    o = await open({ url: D + '/talk.mkv', gloss: G({ ...LV, ear: 'ko', spoken: 'ko', screen: '我们今天到底要去哪里' }) });
    await app.ask('ahead', { token: o.r.token, on: true });
    c = await watch(o);
    ok(c.length === 0 && w.asks.length === 0, '听写：画面上已经有中文字幕，不听了', [c.length, w.asks.length]);
    o = await open({ url: D + '/talk.mkv', gloss: G({ ...LV, ear: 'ko', spoken: 'ko', screen: '우리 오늘 어디 가' }) });
    await app.ask('ahead', { token: o.r.token, on: true });
    c = await watch(o);
    ok(c.length > 20 && w.asks.length > 0, '听写：画面上是韩文的照听', [c.length, w.asks.length, c.slice(0, 3), o.r.error]);
  }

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
