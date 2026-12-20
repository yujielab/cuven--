// 分段直出的闸门（Stream v25.22：内存预算 + 公平调度）：node tests/gate.mjs（先跑一次 tests/make-samples.sh）
// 一、调度本身（hlsGatePick / hlsGateSweep / hlsGateCost：只看状态，拿假的状态和时刻去问）
// 二、整条路：同时来一大批分段请求，照样每一段都对、同时在出的不超过预算、正在看的人不用排在成批下载后面
import vm from 'node:vm';
import * as H from './harness.mjs';

let pass = 0, fail = 0;
const ok = (cond, msg) => { if (cond) { pass++; console.log('  ✓', msg); } else { fail++; console.log('  ✗', msg); } };
const sleep = ms => new Promise(r => setTimeout(r, ms));
const MB = 1048576;

console.log('\n■ 调度：先后、预算、回填、防漏');
{
  const X = await H.internals();
  const K = vm.runInContext('({ HLS_GATE_PASS_MS, HLS_GATE_DEAD_MS, HLS_GATE_IDLE_MS, HLS_GATE_RESERVE, HLS_GATE_BULK_N, HLS_FLIGHT_MS })', X);
  const mk = () => { const G = X.hlsGateNew(); G.budget = 64 * MB; return G; };
  let seq = 0;
  const wait = (G, who, cost, o = {}) => {
    const w = { who, flag: !!o.flag, cost: cost * MB, k: o.k ?? 0, idh: o.idh || 'f1', seq: ++seq, at: o.at ?? 1000, beat: o.beat ?? 1000, gone: false };
    G.waiting.push(w);
    return w;
  };
  const admit = (G, w, now = 1000) => X.hlsGateAdmit(G, w, now);
  const run = (G, now = 1000) => {            // 一直放到放不进去为止，回放行的先后
    const order = [];
    for (;;) { const w = X.hlsGatePick(G, now); if (!w) return order; admit(G, w, now); order.push(w); }
  };

  // 开销：小段按它自己的字节数，大段按回源窗口封顶
  const c2 = X.hlsGateCost({}, 2 * MB), c60 = X.hlsGateCost({}, 60 * MB), c300 = X.hlsGateCost({}, 300 * MB);
  ok(c2 === 5 * MB && c60 === 24 * MB, `开销估算：2MB 的段 ${c2 / MB}MB，60MB 的段 ${c60 / MB}MB（窗口封顶）`);
  ok(c300 > c60 && c300 < 70 * MB, `特别大的段切片也大：300MB 的段 ${Math.round(c300 / MB)}MB`);

  // 预算：成批下载最多用到 75%，正在看的人还进得来
  let G = mk();
  for (let i = 0; i < 10; i++) wait(G, 'A', 24, { flag: true, k: i });
  let order = run(G);
  ok(order.length === 2 && G.waiting.length === 8, `成批下载的 4K 大段（每段 24MB）：同时只出 2 段（48MB = 预算的 75%），其余 8 段等着`);
  const p = wait(G, 'P', 13);
  ok(X.hlsGatePick(G, 1000) === p, '这时正在看的人来了一段（13MB）：马上放行，不用等成批的出完');
  admit(G, p);
  ok(X.hlsGatePick(G, 1000) === null, '再来的成批请求照旧等着');

  // 没人在出：比预算还大的也放行
  G = mk();
  const huge = wait(G, 'A', 200, { flag: true });
  ok(X.hlsGatePick(G, 1000) === huge, '没有人在出时来的那一段总是放行（比预算还大的段也出得来）');

  // 公平：在途字节少的客户端先 → 两个人同时下，轮着来
  G = mk();
  for (let i = 0; i < 6; i++) wait(G, 'A', 8, { flag: true, k: i });
  for (let i = 0; i < 6; i++) wait(G, 'B', 8, { flag: true, k: i });
  order = run(G).map(w => w.who).join('');
  ok(order === 'ABABAB', `两个人同时成批下载：轮着放行（${order}），各得一半；不是先到的把名额占满`);
  // 一次只放得进一段时也轮着来（只看「现在在途多少」的话，每次都打平，先到的那个人会一直赢）
  G = mk();
  G.budget = 8 * MB;
  for (let i = 0; i < 4; i++) wait(G, 'A', 5, { flag: true, k: i });
  for (let i = 0; i < 4; i++) wait(G, 'B', 5, { flag: true, k: i });
  const one = [];
  for (let i = 0; i < 8; i++) { const w = X.hlsGatePick(G, 1000); one.push(w.who); const t = admit(G, w); G.active.delete(t); }
  ok(one.join('') === 'ABABABAB', `一次只出得了一段：照样轮着来（${one.join('')}）—— 按已经得到的服务排，不是按谁先到`);
  // 后来的人从现在算起，不翻旧账：A 已经下了很多，B 才来，B 不会连着占好几轮
  G = mk();
  G.budget = 8 * MB;
  for (let i = 0; i < 20; i++) { const w = wait(G, 'A', 5, { flag: true, k: i }); const t = admit(G, w); G.active.delete(t); }
  for (let i = 0; i < 3; i++) wait(G, 'A', 5, { flag: true, k: 20 + i });
  for (let i = 0; i < 3; i++) wait(G, 'B', 5, { flag: true, k: i });
  const late = [];
  for (let i = 0; i < 6; i++) { const w = X.hlsGatePick(G, 1000); late.push(w.who); const t = admit(G, w); G.active.delete(t); }
  ok(late.join('') === 'BABABA', `A 已经下了 20 段、B 才来：从现在起一人一段（${late.join('')}），B 不补以前没用的份`);
  // 只有一个人时整个预算（成批那一档）都给他
  G = mk();
  for (let i = 0; i < 20; i++) wait(G, 'A', 5, { flag: true, k: i });
  order = run(G);
  ok(order.length === 9, `只有一个人在下小段（每段 5MB）：同时出 ${order.length} 段，预算不空着`);

  // 同一个客户端同一部片：靠前的分段先
  G = mk();
  G.budget = 8 * MB;
  for (const k of [9, 3, 7, 12, 5]) wait(G, 'A', 5, { flag: true, k });
  const ks = [];
  for (let i = 0; i < 5; i++) { const w = X.hlsGatePick(G, 1000); ks.push(w.k); const t = admit(G, w); G.active.delete(t); }
  ok(ks.join(',') === '3,5,7,9,12', `同一部片里靠前的分段先出（${ks.join(',')}），不按系统发请求的先后`);
  // 两部片：先出等得最久的那个在下的那一部
  G = mk();
  G.budget = 8 * MB;
  wait(G, 'A', 5, { flag: true, idh: 'x', k: 9 });
  wait(G, 'A', 5, { flag: true, idh: 'y', k: 1 });
  wait(G, 'A', 5, { flag: true, idh: 'x', k: 3 });
  const two = [];
  for (let i = 0; i < 3; i++) { const w = X.hlsGatePick(G, 1000); two.push(w.idh + w.k); const t = admit(G, w); G.active.delete(t); }
  ok(two.join(',') === 'x3,x9,y1', `同一个客户端两部片：${two.join(',')}`);

  // 没带标记的老版本：同时挂着 4 段以上的算成批；只挂一两段的是正在看的人，排前面
  G = mk();
  G.budget = 8 * MB;
  for (let i = 0; i < 6; i++) wait(G, 'C', 5, { k: i });
  const d = wait(G, 'D', 5);
  ok(X.hlsGatePick(G, 1000) === d, '老版本（不带标记）一下来 6 段：按成批算；后到的另一个人只来 1 段，排到它们前面');
  G = mk();
  for (let i = 0; i < 4; i++) wait(G, 'C', 5, { k: i });
  ok(run(G).length === 4, '只挂着 4 段：还算正在看（视频 + 音轨 + 起播时多要的一两段），不受 75% 那一档限制');

  // 回填：排第一的放不进去，1.5 秒内后面的小段可以先走；过了就都让着它
  G = mk();
  for (let i = 0; i < 2; i++) admit(G, wait(G, 'S', 20, { flag: true }));         // S 已经占着 40MB
  const big = wait(G, 'F', 24, { flag: true, at: 1000 });                       // F 一段没有：排第一，但 40 + 24 > 48
  const small = wait(G, 'S', 6, { flag: true, at: 1000 });
  ok(X.hlsGatePick(G, 1000 + 500) === small, '排第一的大段放不进去：0.5 秒时后面放得进的小段先走（回填）');
  ok(X.hlsGatePick(G, 1000 + K.HLS_GATE_PASS_MS + 1) === null, '它等过 1.5 秒：后面的都让着它，不会一直被小段插队饿死');
  for (const t of [...G.active]) { G.active.delete(t); break; }
  ok(X.hlsGatePick(G, 1000 + K.HLS_GATE_PASS_MS + 1) === big, '有一段出完、腾出地方：轮到它');

  // 防漏：等的人太久没看过、在出的太久没动静，都清掉
  G = mk();
  const dead = wait(G, 'A', 5, { beat: 1000 });
  const live = wait(G, 'B', 5, { beat: 1000 + K.HLS_GATE_DEAD_MS });
  const stuck = admit(G, wait(G, 'Z', 50, { beat: 1000 + K.HLS_GATE_DEAD_MS }), 1000);
  X.hlsGateSweep(G, 1000 + K.HLS_GATE_DEAD_MS + 1);
  ok(G.waiting.length === 1 && G.waiting[0] === live && dead.gone === true, '等的人 2 秒没看过（连接断了、请求被收走）：从队里清掉，不挡后面的');
  ok(G.active.has(stuck), '在出的那一段才 2 秒没动静：还算在');
  X.hlsGateSweep(G, 1000 + K.HLS_GATE_IDLE_MS + 1);
  ok(!G.active.has(stuck) && G.n.reaped === 1, '在出的 2 分钟没动静（所在请求被半路收走）：令牌收回，预算不会一直被占着');
  const pf = { who: 'prefetch', flag: true, cost: 5 * MB, at: 1000, ttl: K.HLS_FLIGHT_MS + 5000 };
  G.active.add(pf);
  X.hlsGateSweep(G, 1000 + K.HLS_FLIGHT_MS + 5001);
  ok(!G.active.has(pf), '预取的令牌到它自己的时限就收回');
}

console.log('\n■ 整条路：一大批分段同时来');
{
  H.env.HLS_PREFETCH = '0';                // 不走边缘缓存：每一段都直出（闸门管的就是直出）
  H.env.HLS_GATE_MB = '4';                 // 预算调到最小：样片的小段（每段开销约 1.3–2.2MB）也排得起队
  const file = '/Movies/still_hevc.mkv';
  const b = `/hls/${H.token(file)}/`;
  const idh = /\n([^/\n]+)\/v\.m3u8/.exec(await (await H.call(b + 'master.m3u8')).text())[1];
  const n = ((await (await H.call(`${b}${idh}/v.m3u8`)).text()).match(/\.m4s/g) || []).length;
  const get = async (k, headers = {}) => {
    const r = await H.call(`${b}${idh}/v/${k}.m4s`, 'GET', headers);
    return { status: r.status, queued: +(r.headers.get('x-cuven-queued') || 0), body: Buffer.from(await r.arrayBuffer()), at: Date.now() };
  };
  // 参照：一段一段要
  const ref = [];
  for (let k = 0; k < n; k++) ref.push((await get(k)).body);
  ok(n >= 6 && ref.every(x => x.length > 1000), `参照：${n} 段，一段一段要都出得来`);

  // 数同时在回源的连接（样片每段不到 1MB：一段就一条回源连接）
  const realFetch = globalThis.fetch;
  let open = 0, peak = 0;
  globalThis.fetch = async (input, init) => {
    const res = await realFetch(input, init);
    const u = typeof input === 'string' ? input : input.url;
    if (!u.startsWith('https://dl.mock/') || !res.body) return res;
    open++; peak = Math.max(peak, open);
    let closed = false;
    const done = () => { if (!closed) { closed = true; open--; } };
    const rd = res.body.getReader();
    const body = new ReadableStream({
      async pull(c) { try { const r = await rd.read(); if (r.done) { done(); c.close(); } else c.enqueue(r.value); } catch (e) { done(); c.error(e); } },
      cancel(reason) { done(); return rd.cancel(reason); },
    });
    return new Response(body, { status: res.status, headers: res.headers });
  };
  H.net.chunkDelayMs = 6;                  // 每 64KB 停 6 毫秒：一段要出几十毫秒，看得出谁先谁后

  // 两个人同时成批下载（新版本带标记），每人把所有分段一起要
  open = 0; peak = 0;
  const t0 = Date.now();
  const jobs = [];
  for (const ip of ['10.0.0.1', '10.0.0.2']) for (let k = 0; k < n; k++) jobs.push(get(k, { 'CF-Connecting-IP': ip, 'X-Cuven-Batch': '1' }).then(r => ({ ...r, k, ip })));
  // 0.1 秒以后正在看的人来要一段
  const viewer = sleep(100).then(() => get(3, { 'CF-Connecting-IP': '10.0.0.9' })).then(r => ({ ...r, k: 3 }));
  const res = await Promise.all(jobs);
  const v = await viewer;
  ok(res.every(r => r.status === 200 && r.body.equals(ref[r.k])), `两个人各把 ${n} 段一起要（${res.length} 个请求）：每一段都回 200、和一段一段要的逐字节一样`);
  ok(peak <= 3, `同时在回源的最多 ${peak} 条（没有闸门时是 ${res.length} 条一起）`);
  ok(res.filter(r => r.queued > 0).length >= res.length - 4, `排过队的 ${res.filter(r => r.queued > 0).length} 个（回头带着 X-Cuven-Queued）`);
  const byIp = ip => res.filter(r => r.ip === ip).sort((x, y) => x.at - y.at).map(r => r.k).join(',');
  ok(byIp('10.0.0.1') === [...Array(n).keys()].join(',') && byIp('10.0.0.2') === [...Array(n).keys()].join(','),
    `每个人的分段按先后出完（${byIp('10.0.0.1')}）`);
  const firstDone = ip => Math.min(...res.filter(r => r.ip === ip).map(r => r.at)) - t0, lastDone = ip => Math.max(...res.filter(r => r.ip === ip).map(r => r.at)) - t0;
  ok(Math.abs(lastDone('10.0.0.1') - lastDone('10.0.0.2')) < (Date.now() - t0) * 0.35,
    `两个人差不多同时下完（${lastDone('10.0.0.1')} / ${lastDone('10.0.0.2')} 毫秒），不是一个下完才轮到另一个`);
  const after = res.filter(r => r.at > v.at).length;
  ok(v.status === 200 && v.body.equals(ref[3]) && after >= res.length / 2,
    `正在看的人中途来要一段：等了 ${v.queued} 毫秒就出了，这时成批的还有 ${after} 段没出完`);

  // 老版本（不带标记）一下来一大批：照样限得住
  open = 0; peak = 0;
  const old = await Promise.all([...Array(n).keys()].map(k => get(k, { 'CF-Connecting-IP': '10.0.0.3' }).then(r => ({ ...r, k }))));
  ok(old.every(r => r.status === 200 && r.body.equals(ref[r.k])) && peak <= 3, `老版本不带标记、${n} 段一起要：都对，同时在回源的最多 ${peak} 条`);

  // 等着的时候客户端走了：不占名额、不挡后面的
  open = 0; peak = 0;
  const acs = [];
  const gone = [...Array(n).keys()].map(k => {
    const ac = new AbortController();
    acs.push(ac);
    return H.worker.fetch(new Request(`https://w.test${b}${idh}/v/${k}.m4s`, { headers: { 'CF-Connecting-IP': '10.0.0.4', 'X-Cuven-Batch': '1' }, signal: ac.signal }), H.env, H.ctx)
      .then(async r => { try { await r.arrayBuffer(); } catch {} return r.status; }).catch(() => 0);
  });
  await sleep(40);
  for (const ac of acs) ac.abort();
  await Promise.all(gone);
  const t1 = Date.now();
  const again = await get(2, { 'CF-Connecting-IP': '10.0.0.5' });
  ok(again.status === 200 && again.body.equals(ref[2]) && Date.now() - t1 < 3000, `一大批请求等到一半全走了：后面的人照常出（${Date.now() - t1} 毫秒），名额没有被占着`);

  // 体检页看得到闸门
  const health = await (await H.call('/health')).text();
  ok(/分段直出的闸门/.test(health) && /排过队 \d+/.test(health), '体检页有一行闸门的状态（在出、在等、排过队、回 503、回收）');

  // 一段比整个预算还大（没人在出时）：照样出得来；直出出错时令牌交还
  H.net.chunkDelayMs = 0;
  H.net.fail = (f, start) => start > 0;
  const bad = await get(1, { 'CF-Connecting-IP': '10.0.0.6' }).catch(e => ({ status: 0, err: e }));
  H.net.fail = null;
  const fine = await get(1, { 'CF-Connecting-IP': '10.0.0.6' });
  ok(fine.status === 200 && fine.body.equals(ref[1]), `回源半路断了的那一段（${bad.status || '流中断'}）之后：再要照常出，令牌没有漏`);

  globalThis.fetch = realFetch;
  delete H.env.HLS_PREFETCH;
  delete H.env.HLS_GATE_MB;
}

console.log('\n■ 开着边缘缓存（平常的样子）：闸门不碍事');
{
  const file = '/Movies/still_hevc.mkv';
  const b = `/hls/${H.token(file)}/`;
  const idh = /\n([^/\n]+)\/v\.m3u8/.exec(await (await H.call(b + 'master.m3u8')).text())[1];
  const seq = [];
  for (let k = 0; k < 4; k++) {
    const r = await H.call(`${b}${idh}/v/${k}.m4s`);
    seq.push({ status: r.status, queued: r.headers.get('x-cuven-queued'), n: (await r.arrayBuffer()).byteLength });
  }
  await Promise.all(H.pending.splice(0));
  ok(seq.every(x => x.status === 200 && x.n > 1000 && !x.queued), '一段一段看（预取开着）：都不排队');
  const keys = [...caches.default.m.keys()].filter(x => x.includes('/seg2/'));
  ok(keys.length > 0, `预取照常把后面的段写进边缘缓存（${keys.length} 条）`);
}

console.log(`\n${pass} 通过，${fail} 失败`);
process.exit(fail ? 1 : 0);
