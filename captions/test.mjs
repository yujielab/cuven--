// 字幕翻译服务的本机测试：Miniflare 跑真的 Worker + Durable Object；Gemma、DeepL、账户服务、节目资料都是替身，
// 发出去的每一个请求都落到 net() 里，出不了本机。
// 用法：node captions/test.mjs captions/worker.js（在装了 miniflare 的目录里跑）
import { createRequire } from 'node:module';
import fs from 'node:fs';
import path from 'node:path';
const { Miniflare, Response } = createRequire(path.join(process.cwd(), '/'))('miniflare');

let pass = 0, fail = 0;
const ok = (c, m, x) => { if (c) { pass++; console.log('  ✓', m); } else { fail++; console.log('  ✗', m, x !== undefined ? JSON.stringify(x).slice(0, 500) : ''); } };
const J = (v, status = 200) => new Response(JSON.stringify(v), { status, headers: { 'Content-Type': 'application/json' } });

/** 线上的时间太长：调小了再跑。名字对不上就停 */
function quick(s, over) {
  for (const [name, v] of Object.entries(over)) {
    const re = new RegExp(`(\\b${name} = )[^,;]+`);
    if (!re.test(s)) throw new Error('没找到 ' + name);
    s = s.replace(re, `$1${v}`);
  }
  return s;
}
const source = fs.readFileSync(process.argv[2], 'utf8');

/** 外面的世界。world 里的几样测试时随便改 */
function make(over = {}) {
  const w = { ai: [], deepl: [], me: [], meta: [], notes: null, write: null, translate: null, status: 200, aiFail: 0, ...over.world };
  const lines = t => t.split('\n').map(l => /^(\d+)\|(.*)$/.exec(l)).filter(Boolean).map(m => [Number(m[1]), m[2]]);
  async function net(req) {
    const u = new URL(req.url);
    if (u.hostname === 'security.cuven.us') {
      w.me.push(Object.fromEntries(req.headers));
      const t = req.headers.get('Authorization').slice(7);
      return t === 'old' ? J({}, 401) : J({ user: { id: t, name: t } });
    }
    if (u.hostname === 'meta.test') { w.meta.push(u.search); return w.card ? J(w.card) : J(null, 502); }
    if (u.hostname.endsWith('deepl.com')) {
      const b = await req.json();
      w.deepl.push({ host: u.hostname, auth: req.headers.get('Authorization'), b });
      if (w.deeplMs) await new Promise(r => setTimeout(r, w.deeplMs));
      if (w.status !== 200) return J({ message: 'x' }, typeof w.status === 'function' ? w.status(b) : w.status);
      const p = [...b.text[0].matchAll(/<p id="(\d+)">([\s\S]*?)<\/p>/g)].map(m => `<p id="${m[1]}">${(w.translate || (x => '直译' + x.replace(/[A-Za-z ]+/g, '')))(m[2], m[1])}</p>`);
      return J({ translations: [{ text: p.join('') }] });
    }
    if (u.hostname === 'ai.test') {
      const { model, input } = await req.json(), [sys, user] = input.messages.map(m => m.content);
      const step = sys.includes('你来写最后上屏的') ? 'write' : 'read';
      w.ai.push({ model, step, sys, user, input });
      if (w.aiFail > 0) { w.aiFail--; return J({ error: 'busy' }, 500); }
      const text = step === 'read' ? (w.notes ? w.notes(sys, user) : '#人物\n主持人|毒舌|嘴毒\n#梗\n0|好笑|这么说\n#叫法\nBatter Half|面糊另一半')
        : (w.write || (r => r.map(([i]) => `${i}|定稿${i}`).join('\n')))(lines(user.split('要写的：').pop()), user);
      return J({ choices: [{ message: { content: text } }], usage: { prompt_tokens: w.tokens?.[0] ?? 2000, completion_tokens: w.tokens?.[1] ?? 500 } });
    }
    return J({ error: 'no such host ' + u.hostname }, 599);
  }
  const script = quick(source, { DRAFT_WAIT: 2000, FINAL_WAIT: 4000, RETRY: 60, ...over.quick }).replace('await sleep(1500)', 'await sleep(5)')
    // 看看存着的那一份里到底有什么
    .replace("if (op === 'look')", "if (op === 'saved') return json(await this.ctx.storage.get('b'));\n    if (op === 'look')");
  const mf = new Miniflare({
    workers: [
      { name: 'captions', modules: true, script, compatibilityDate: '2026-08-01',
        durableObjects: { BATCH: { className: 'CaptionBatch', useSQLite: true }, SHOW: { className: 'CaptionShow', useSQLite: true }, METER: { className: 'CaptionMeter', useSQLite: true } },
        serviceBindings: { SECURITY: net }, bindings: { DEEPL_KEY: over.key ?? 'test-key:fx', META: 'http://meta.test' }, wrappedBindings: { AI: 'ai' }, outboundService: net },
      { name: 'ai', modules: true, serviceBindings: { NET: net },
        script: 'export default env => ({ run: async (model, input) => { const r = await env.NET.fetch("http://ai.test/", { method: "POST", body: JSON.stringify({ model, input }) }); if (!r.ok) throw Object.assign(new Error("ai"), { status: r.status }); return await r.json(); } })' },
    ],
  });
  const post = async (b, who = 'ann', raw) => { const r = await mf.dispatchFetch('https://captions.cuven.us/v1/captions', { method: 'POST', headers: { ...(who ? { Authorization: 'Bearer ' + who } : {}), 'User-Agent': 'Cuven/1 iPhone' }, body: raw ?? JSON.stringify(b) }); return { code: r.status, ...(await r.json()) }; };
  const saved = async key => { const ns = await mf.getDurableObjectNamespace('BATCH', 'captions'); return await (await ns.get(ns.idFromName(key)).fetch('http://do/saved', { method: 'POST', body: '{}' })).json(); };
  return { w, mf, post, saved, done: () => mf.dispose() };
}
const EN = ["CALLUM: Um, that's a scone.", 'Forty-one minutes left, 41!', '', 'Subsidence, darling.'];

console.log('— 一批从直译到定稿');
{
  const { w, post, saved, done } = make({ world: { card: { title: '面糊另一半', original_title: 'Batter Half', genres: ['真人秀'], overview: '烘焙加相亲。', origin_country: ['GB'], original_language: 'en', cast: [{ name: 'Maureen' }] } } });
  w.translate = (x, i) => ['卡勒姆：呃，那是司康', '还剩41分钟，41！', '', '沉降，亲爱的'][i];
  w.write = r => r.map(([i]) => `${i}|${['呃，这是司康', '还剩41分钟！', '', '亲爱的，你这叫地基下沉'][i]}`).join('\n');
  const ask = { lang: 'en', show: 77, lines: EN };
  const d = await post({ ...ask, want: 'draft' });
  ok(d.code === 200 && ['draft', 'final'].includes(d.state) && d.key?.length === 32, '先回直译', d);
  if (d.state === 'draft') ok(d.lines[0] === '呃，那是司康' && d.lines[2] === '', '直译里「名字：」去掉了，空的那句还是空的', d);
  const f = await post({ ...ask, want: 'final' });
  ok(f.state === 'final' && f.lines.join('/') === '呃，这是司康/还剩41分钟！//亲爱的，你这叫地基下沉', '再回定稿', f);
  ok(w.ai.map(a => a.step).join() === 'read,write', 'Gemma 只叫了两次', w.ai.map(a => a.step));
  ok(w.deepl.length === 1 && w.deepl[0].host === 'api-free.deepl.com' && w.deepl[0].b.target_lang === 'ZH-HANS' && w.deepl[0].b.source_lang === 'EN', 'DeepL 只叫了一次');
  const wr = w.ai[1];
  ok(wr.sys.includes('《面糊另一半》（原名 Batter Half），英国真人秀节目') && wr.sys.includes('烘焙加相亲') && wr.sys.includes('常驻：Maureen'), '写的时候知道是什么节目');
  ok(wr.sys.includes('英美综艺') && wr.sys.includes('老字幕'), '有国家习惯和角色');
  ok(wr.user.includes("0|原文：CALLUM: Um, that's a scone.｜直译：呃，那是司康") && !/^2\|/m.test(wr.user), '原文和直译都给了，空的不给', wr.user);
  ok(wr.input.chat_template_kwargs.enable_thinking === false && wr.model === '@cf/google/gemma-4-26b-a4b-it', '模型和参数');
  const again = await post({ ...ask, want: 'draft' }, 'bob');
  ok(again.state === 'final' && w.ai.length === 2 && w.deepl.length === 1, '别人再要同一批：直接给，不再翻');
  // 隐私说明里写着「译文不与您的账户关联」
  const kept = await saved(f.key);
  ok(kept.final?.length === 4 && kept.lines[1].startsWith('Forty') && !/uid|"ann"|"bob"/.test(JSON.stringify(kept)), '存着的只有原文、译文和节目编号，不记是谁要的', kept);
  // 叫法记住了，下一批用得上；接上文
  await post({ lang: 'en', show: 77, lines: ['Next line.'], prev: f.key, want: 'final' });
  ok(w.ai[2].sys.includes('Batter Half＝面糊另一半') && w.deepl[1].b.custom_instructions.some(x => x.includes('Batter Half=面糊另一半')), '定过的叫法带给下一批');
  ok(w.ai[3].user.includes('前面刚放过的') && w.ai[3].user.includes('Subsidence, darling. → 亲爱的，你这叫地基下沉'), '前一批的原文和定稿带着');
  ok(w.meta.length === 1, '节目资料只问一次', w.meta);
  ok(w.me.every(h => h['user-agent'] === 'Cuven/1 iPhone') && w.me.length === 2, '认人时带上原来的 User-Agent，同一个人五分钟里只问一次', w.me.length);
  await done();
}

console.log('— 写坏了的用直译顶上');
{
  const { w, post, done } = make();
  w.translate = (x, i) => ['还剩41分钟', '没问题', '直译三', '直译四'][i];
  w.write = () => '0|快点快点\n1|no problem at all my friend\n2|뭐라고\n3|好的';
  const f = await post({ lang: 'en', lines: ['41 minutes left', 'No problem at all', 'What did you say', 'Fine'], want: 'final' });
  ok(f.lines?.join('/') === '还剩41分钟/没问题/直译三/好的', '丢了数字的、没译的、写成别的文字的', f);
  w.write = () => '0|只有一句';
  const s = await post({ lang: 'en', lines: ['a b', 'c d', 'e f', 'g h'], want: 'final' });
  ok(s.state === 'draft' && !s.last, '一半都没写出来：不算，先给直译', s);
  w.write = null;
  await new Promise(r => setTimeout(r, 80));
  const t = await post({ lang: 'en', lines: ['a b', 'c d', 'e f', 'g h'], want: 'final' });
  ok(t.state === 'final' && t.lines[3] === '定稿3', '过一会儿再要，重新做成了', t);
  await done();
}

console.log('— 读懂那一步写得不干净');
{
  const { w, post, done } = make();
  w.notes = () => '#人物\n名字|身份|口气\n罗茜|选手|客气\n#梗\n#叫法\n原文|中文\nNoodle|面条（或保留原名）\nthe bed|床位';
  w.write = r => r.map(([i]) => `${i}|- 好${i}`).join('\n');
  const f = await post({ lang: 'en', show: 5, lines: ['Noodle!', '- Hi. - Bye.'], want: 'final' });
  ok(f.lines.join('/') === '好0/- 好1', '多写的「- 」去掉，两个人各说一句的留着', f);
  ok(!w.ai[1].sys.includes('名字|身份') && w.ai[1].sys.includes('Noodle＝面条，the bed＝床位'), '抄来的格式不当内容，括号里的话不要');
  await post({ lang: 'en', show: 5, lines: ['Again.'], want: 'final' });
  ok(w.ai[2].sys.includes('已经定好的叫法：Noodle＝面条') && !w.ai[2].sys.includes('床位'), '整部节目只记名字', w.ai[2].sys.slice(-120));
  await done();
}

console.log('— 没有直译、没有 Gemma');
{
  const a = make({ key: '' });
  const f = await a.post({ lang: 'ko', lines: ['안녕', '그래'], want: 'final' });
  ok(f.state === 'final' && a.w.deepl.length === 0 && !a.w.ai[1].user.includes('直译'), '没有 DeepL 的钥匙：只靠 Gemma', f);
  ok(a.w.ai[1].sys.includes('韩国综艺') && a.w.ai[1].sys.includes('막내＝老幺'), '不知道是哪部节目：照语言给习惯和行话');
  await a.done();

  const b = make({ world: { status: 456 } });
  await b.post({ lang: 'en', lines: ['one'], want: 'final' });
  const n = b.w.deepl.length;
  await b.post({ lang: 'en', lines: ['two'], want: 'final' });
  ok(n === 1 && b.w.deepl.length === 1, 'DeepL 说额度用完了：不再去问', b.w.deepl.length);
  await b.done();

  const c = make({ world: { status: x => (x.custom_instructions ? 400 : 200) } });
  const o = await c.post({ lang: 'sw', lines: ['habari'], want: 'draft' });
  ok(c.w.deepl.length >= 1, '有的语言不认「怎么译」：不带着再来一次', c.w.deepl.length);
  await c.done();

  const d = make({ quick: { NEURONS_DAY: 150 }, world: { tokens: [3000, 1000] } });
  const one = await d.post({ lang: 'en', lines: ['one 1'], want: 'final' });
  const two = await d.post({ lang: 'en', lines: ['two 2'], want: 'final' });
  ok(one.state === 'final' && two.state === 'draft' && two.last && two.wait > 60 && d.w.ai.length === 2, '今天的额度用到头：只给直译，说今天不用再问', { one, two, ai: d.w.ai.length });
  await d.done();

  const e = make({ world: { aiFail: 99 } });
  let r;
  for (let i = 0; i < 4; i++) { r = await e.post({ lang: 'en', lines: ['x y'], want: 'final' }); await new Promise(z => setTimeout(z, 80)); }
  ok(r.state === 'draft' && r.last && e.w.ai.length === 6, 'Gemma 一直不行：试三回（每回两次）就停', { r, ai: e.w.ai.length });
  await e.done();
}

console.log('— 手机听写出来的');
{
  const { w, post, done } = make();
  w.notes = () => '#句\n0|이번 주 목요일에 만나요\n1|완전히 다른 문장으로 바뀌었습니다 정말로\n#人物\n#梗\n#叫法\n';
  w.write = r => r.map(([i]) => `${i}|好${i}`).join('\n');
  const f = await post({ lang: 'ko', heard: true, lines: ['이번 주 목욕일에 만나요', '네 알겠습니다'], want: 'final' });
  const wr = w.ai.find(a => a.step === 'write').user;
  ok(f.state === 'final' && w.ai[0].sys.includes('语音识别结果'), '告诉它有听错的字');
  ok(wr.includes('0|原文：이번 주 목요일에 만나요') && !/0\|원?.*直译/.test(wr.split('\n')[0]), '改过的字用改好的，不带照着错字译的直译', wr);
  ok(wr.includes('1|原文：네 알겠습니다'), '改得面目全非的不要', wr);
  await done();
}

console.log('— 不该进来的');
{
  const { w, post, done } = make({ quick: { USER_LINES: 5 } });
  ok((await post({ lang: 'en', lines: ['a'] }, null)).code === 401 && (await post({ lang: 'en', lines: ['a'] }, 'old')).code === 401, '没登录、过期的');
  ok((await post(null, 'ann', 'not json')).code === 400 && (await post({ lang: 'en', lines: [] })).code === 400 && (await post({ lang: 'en', lines: Array(41).fill('a') })).code === 400 && (await post({ lang: 'e', lines: ['a'] })).code === 400 && (await post({ lang: 'en', lines: [1] })).code === 400, '看不懂的');
  ok((await post({ lang: 'zh-Hans', lines: ['好'] })).error === 'chinese', '已经是中文的');
  ok((await post({ lang: 'en', lines: ['a'.repeat(500)] })).code === 413 && (await post(null, 'ann', 'x'.repeat(70000))).code === 413, '太长的');
  ok(w.ai.length === 0 && w.deepl.length === 0, '这些都没有去翻');
  await post({ lang: 'en', lines: ['1 a', '2 b', '3 c', '4 d'], want: 'final' });
  const over = await post({ lang: 'en', lines: ['5 e', '6 f'], want: 'final' });
  ok(over.code === 429 && over.last && over.wait > 0, '一天翻得太多', over);
  ok((await post({ lang: 'en', lines: ['1 a', '2 b', '3 c', '4 d'], want: 'final' })).state === 'final', '翻过的不算在里头');
  ok((await post({ lang: 'en', lines: ['5 e', '6 f'], want: 'final' }, 'bob')).state === 'final', '别人不受影响');
  // 两个人同时要同一批
  const k = w.ai.length, two = await Promise.all([post({ lang: 'en', lines: ['same'], want: 'final' }, 'bob'), post({ lang: 'en', lines: ['same'], want: 'final' }, 'cat')]);
  ok(two.every(t => t.state === 'final') && w.ai.length === k + 2, '同时要同一批：只翻一次', w.ai.length - k);
  const bar = await post({ lang: 'en', lines: ['a|b\nc'], want: 'final' }, 'cat');
  ok(bar.state === 'final' && w.ai.at(-1).user.includes('0|原文：a b c'), '竖线、换行变成空格，编号不会乱', w.ai.at(-1).user);
  await done();
}

console.log('— 直译：冒号是时间、比分、任务时不剥，是名字才剥');
{
  const { w, post, done } = make();
  w.translate = (x, i) => ['9:30准时开始', '3:2', '今天的任务：活下来', '卡勒姆：规矩简单'][i];
  const d = await post({ lang: 'en', lines: ['We start at 9:30 sharp.', 'The score is 3:2.', "Today's mission: survive.", 'CALLUM: The rule is simple.'], want: 'draft' });
  ok(d.state === 'draft' && d.lines.join('/') === '9:30准时开始/3:2/今天的任务：活下来/规矩简单', '时间、比分、任务都在，只有名字剥掉', d.lines);
  await done();
}

console.log('— 定稿不剥冒号，带「・」的人名也留得住');
{
  const { w, post, done } = make();
  w.write = () => '0|9点30准时开始\n1|有请松子・DELUXE';
  const f = await post({ lang: 'en', lines: ['We start at 9:30.', 'Here comes Matsuko Deluxe.'], want: 'final' });
  ok(f.lines.join('/') === '9点30准时开始/有请松子・DELUXE', '定稿里的冒号、人名里的「・」都不动', f.lines);
  await done();
}

console.log('— Gemma 没额度、直译还没到：先别说 last');
{
  const d = make({ quick: { NEURONS_DAY: 1, FINAL_WAIT: 30 }, world: { deeplMs: 400 } });
  const r1 = await d.post({ lang: 'en', lines: ['hi there'], want: 'final' });
  ok(!r1.last, 'Gemma 没额度、直译还在路上：不说 last（不然客户端歇一小时）', r1);
  await new Promise(z => setTimeout(z, 700));
  const r2 = await d.post({ lang: 'en', lines: ['hi there'], want: 'final' });
  ok(r2.state === 'draft' && r2.last, '直译到了：这回才 draft + last', r2);
  await d.done();
}

console.log('— 一个账户用不满大家的');
{
  const d = make({ quick: { ACCOUNT_NEURONS: 300 }, world: { tokens: [3000, 1000] } });
  let last;
  for (let i = 0; i < 6; i++) last = await d.post({ lang: 'en', lines: [`line ${i}`], want: 'final' }, 'greedy');
  ok(last.state !== 'final', '同一账户用到账户上限：不再给定稿', last);
  const other = await d.post({ lang: 'en', lines: ['fresh one'], want: 'final' }, 'other');
  ok(other.state === 'final', '别的账户照常给定稿', other);
  await d.done();
}

console.log('— 两个人同一刻要同一批');
{
  const d = make({ quick: { ACCOUNT_NEURONS: 600 }, world: { tokens: [3000, 1000], deeplMs: 60 } });
  for (let i = 0; i < 12; i++) await d.post({ lang: 'en', lines: [`used ${i}`], want: 'final' }, 'bob');
  await d.post({ lang: 'en', lines: ['warm up'], want: 'draft' }, 'ann');      // 先认过人：下一次到得最快
  const first = d.post({ lang: 'en', lines: ['same moment'], want: 'final' }, 'ann');
  await new Promise(z => setTimeout(z, 25));
  const [a, b] = await Promise.all([first, d.post({ lang: 'en', lines: ['same moment'], want: 'final' }, 'bob')]);
  ok(a.state === 'final' && b.state === 'final', '用量算先来的那个人的：后来的人今天用满了，也不耽误', [a, b]);
  const c = await d.post({ lang: 'en', lines: ['only bob'], want: 'final' }, 'bob');
  ok(c.state !== 'final' && c.wait > 60, '自己用满了：说清楚要等到明天，不是一分钟', c);
  await d.done();
}

console.log(`captions: ${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
