// 强制更新的门槛（Stream v25.23 / v25.24）：/api/stream-sign 对低于门槛的 iOS App——带版本号的新版回 426，
// 没带版本号的旧版回「请更新」的直播画面（/hls/_upgrade/）。node tests/upgrade-gate.mjs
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
  ok(old.status === 200, `旧版 919（没带版本号，从 UA 认）→ 200，给「请更新」画面（${old.status}）`);
  const oj = await old.json();
  ok(oj.hls === '/hls/_upgrade/master.m3u8' && oj.exp === null && oj.sig === null, 'hls 指向 /hls/_upgrade/master.m3u8、不给真签名');
  ok((old.headers.get('cache-control') || '').includes('no-store'), '不缓存');
  const o920 = await (await sign({ 'user-agent': UA(920) })).json();
  ok(o920.hls === '/hls/_upgrade/master.m3u8', '920（也没带版本号）→ 请更新画面');
  const o880 = await (await sign({ 'user-agent': UA(880) })).json();
  ok(o880.hls === '/hls/_upgrade/master.m3u8', '880（还没有整屏锁的旧版）→ 请更新画面');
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

console.log('\n■ 「请更新」直播画面（/hls/_upgrade/，v25.24）');
{
  const get = (name, e = env) => H.worker.fetch(new Request('https://w.test/hls/_upgrade/' + name,
    { headers: { 'user-agent': 'AppleCoreMedia/1.0.0.22B83 (iPhone; U; CPU OS 18_1 like Mac OS X; zh_cn)' } }), e, H.ctx);
  const info = await get('info.json');
  const ij = await info.json();
  ok(info.status === 200 && ij.ok === true, `info.json 200 + ok（旧播放器先问它，200 + ok 才放）`);
  const master = await (await get('master.m3u8')).text();
  ok(master.startsWith('#EXTM3U') && master.includes('live.m3u8') && master.includes('CODECS="avc1.4d401f"'), '主列表指向直播列表、写了编码');
  const live = await get('live.m3u8');
  const lt = await live.text();
  const n = Math.floor(clock / 1000 / 6);
  ok((live.headers.get('content-type') || '').includes('mpegurl') && (live.headers.get('cache-control') || '').includes('no-store'), '直播列表：m3u8、不缓存');
  ok(lt.includes(`#EXT-X-MEDIA-SEQUENCE:${n}\n`) && lt.includes(`#EXT-X-DISCONTINUITY-SEQUENCE:${n}\n`), '媒体序号、不连续序号都按现在的时间算');
  ok((lt.match(/#EXTINF:6\.000,/g) || []).length === 3 && (lt.match(/#EXT-X-DISCONTINUITY\n/g) || []).length === 2, '3 段、段与段之间 DISCONTINUITY');
  ok(!lt.includes('#EXT-X-ENDLIST') && !lt.includes('#EXT-X-PLAYLIST-TYPE'), '直播（没有 ENDLIST）：没有总时长、永远不会「播完」');
  ok(lt.includes(`seg.ts?n=${n}\n`) && lt.includes(`seg.ts?n=${n + 2}\n`), '段的地址带序号');
  later(6_000);
  const lt2 = await (await get('live.m3u8')).text();
  ok(lt2.includes(`#EXT-X-MEDIA-SEQUENCE:${n + 1}\n`) && lt2.includes(`#EXT-X-DISCONTINUITY-SEQUENCE:${n + 1}\n`), '6 秒后往前走一格');
  const seg = await get('seg.ts?n=' + n);
  const b = new Uint8Array(await seg.arrayBuffer());
  ok(seg.status === 200 && (seg.headers.get('content-type') || '') === 'video/mp2t', `片段 video/mp2t（${b.length} 字节）`);
  ok(b.length > 10_000 && b.length % 188 === 0 && b[0] === 0x47 && b[188] === 0x47, 'TS 包对齐（188 字节、0x47 起头）');
  ok((await get('nope')).status === 404, '别的名字 → 404');
  const locked = await get('info.json', { ...env, AUTH_SECRET: 'x'.repeat(32) });
  ok(locked.status === 200, '开了签名也不用签名（静态画面，在鉴权前面）');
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
