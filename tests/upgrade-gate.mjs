// 强制更新的门槛（Stream v25.23）：/api/stream-sign 对低于门槛的 iOS App 回 426。node tests/upgrade-gate.mjs
// 照生产来：AUTH_SECRET 为空（生产没开签名）。门槛从账户服务 /v1/app/status 的 update.minBuild 读——这里把那个地址接到假的上面
import * as H from './harness.mjs';

let pass = 0, fail = 0;
const ok = (cond, msg) => { if (cond) { pass++; console.log('  ✓', msg); } else { fail++; console.log('  ✗', msg); } };

const env = { ...H.env }; delete env.AUTH_SECRET;
const status = { code: 200, body: { lock: null, update: null }, calls: 0 };
const harnessFetch = globalThis.fetch;
globalThis.fetch = async (input, init = {}) => {
  const req = input instanceof Request ? input : new Request(input, init);
  const u = new URL(req.url);
  if (u.host === 'security.cuven.us' && u.pathname === '/v1/app/status') {
    status.calls++;
    return new Response(JSON.stringify(status.body), { status: status.code, headers: { 'content-type': 'application/json' } });
  }
  return harnessFetch(input, init);
};
// 门槛每个 isolate 记 60 秒、问不到 15 秒后再问：用假的钟往前拨，不用真等
let clock = Date.now();
const realNow = Date.now;
Date.now = () => clock;
const later = ms => { clock += ms; };

const UA = b => `Cuven/${b} CFNetwork/1568.200.51 Darwin/24.1.0`;
const sign = (headers = {}) =>
  H.worker.fetch(new Request('https://w.test/api/stream-sign?path=' + encodeURIComponent('/Movies/a.mkv'), { headers }), env, H.ctx);

console.log('\n■ 没开：谁都照常拿到签名');
{
  const r = await sign({ 'user-agent': UA(919) });
  ok(r.status === 200, `旧版（919）没开时照常 200（${r.status}）`);
  const j = await r.json();
  ok(typeof j.hls === 'string' && j.hls.startsWith('/hls/'), 'MKV 照常给 HLS 路径');
}

console.log('\n■ 问不到门槛：放行（宁可不拦，不误伤播放）');
{
  later(61_000);
  status.code = 500;
  ok((await sign({ 'user-agent': UA(919) })).status === 200, '账户服务回 500：旧版照常 200');
  status.code = 200;
}

console.log('\n■ 开：门槛 921（第一个带版本号的 build）');
{
  status.body = { lock: null, update: { minBuild: 921, title: 't', message: 'm', url: 'https://share.cuven.us' } };
  later(16_000);                                      // 上一次问不到：15 秒后再问
  const old = await sign({ 'user-agent': UA(919) });
  ok(old.status === 426, `旧版 919（没带版本号，从 UA 认）→ 426（${old.status}）`);
  const oj = await old.json();
  ok(oj.error === 'upgrade_required' && oj.minBuild === 921, '回 upgrade_required + minBuild 921');
  ok((old.headers.get('cache-control') || '').includes('no-store'), '不缓存');
  ok((await sign({ 'user-agent': UA(920) })).status === 426, '920（也没带版本号）→ 426');
  ok((await sign({ 'x-cuven-build': '920', 'user-agent': UA(920) })).status === 426, '带版本号但太旧（920）→ 426');
  ok((await sign({ 'x-cuven-build': '921', 'user-agent': UA(921) })).status === 200, '新版 921 → 200');
  ok((await sign({ 'x-cuven-build': '930' })).status === 200, '新版 930 → 200');
  ok((await sign({ 'user-agent': UA(921) })).status === 200, '没带版本号但 UA 里够新（921）→ 200（不误拦新版）');
  ok((await sign({ 'user-agent': 'Mozilla/5.0 (iPhone; CPU iPhone OS 18_1 like Mac OS X) AppleWebKit/605.1.15' })).status === 200, '浏览器（网页播放器）→ 200');
  ok((await sign({ 'user-agent': 'CuvenWindows/1.0' })).status === 200, 'Windows 版 → 200');
  ok((await sign({})).status === 200, '什么都没带 → 200');
  const before = status.calls;
  for (let i = 0; i < 5; i++) await sign({ 'user-agent': UA(919) });
  ok(status.calls === before, '门槛记 60 秒：一分钟内不再去问账户服务');
}

console.log('\n■ /stream 不拦（AVPlayer 取的，不带版本号）');
{
  const s = await H.worker.fetch(new Request('https://w.test/stream/Cuven.mp4?path=' + encodeURIComponent('/Movies/a.mp4'),
    { headers: { 'user-agent': 'AppleCoreMedia/1.0.0.22B83 (iPhone; U; CPU OS 18_1 like Mac OS X; zh_cn)' } }), env, H.ctx);
  ok(s.status !== 426, `/stream 不看版本号（${s.status}）`);
}

console.log('\n■ 关：恢复');
{
  status.body = { lock: null, update: null };
  later(61_000);
  ok((await sign({ 'user-agent': UA(919) })).status === 200, '关了：一分钟内旧版恢复');
}

await Promise.all(H.pending);
Date.now = realNow;
console.log(`\n${pass} 通过，${fail} 失败`);
process.exit(fail ? 1 : 0);
