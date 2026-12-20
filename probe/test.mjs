// 延迟探针的本机测试：Miniflare 跑真的 Worker + Durable Object（locationHint 在本机被忽略，但接口、路由、CORS 照跑）。
// 用法：在一个临时目录里 npm i miniflare@4，再 node <仓库>/probe/test.mjs <仓库>/probe/worker.js
import { Miniflare } from 'miniflare';
import fs from 'node:fs';

const script = fs.readFileSync(process.argv[2], 'utf8');
const mf = new Miniflare({
  modules: true,
  script,
  compatibilityDate: '2026-08-01',
  durableObjects: { PROBE: 'Probe' },
});

let pass = 0, fail = 0;
const ok = (c, m) => { if (c) { pass++; console.log('  ✓', m); } else { fail++; console.log('  ✗', m); } };

const get = (path, opts) => mf.dispatchFetch('https://probe.cuven.us' + path, opts);

async function main() {
  // /health
  {
    const res = await get('/health');
    const b = await res.json();
    ok(res.status === 200, '/health 回 200');
    ok(b.ok === true && b.service === 'cuven-probe', '/health 回 { ok:true, service:cuven-probe }');
    ok(res.headers.get('access-control-allow-origin') === '*', '/health 带 CORS');
    ok(res.headers.get('cache-control') === 'no-store', '/health no-store');
  }

  // /p?r=apac —— 好区域
  {
    const res = await get('/p?r=apac');
    ok(res.status === 200, '/p?r=apac 回 200');
    const b = await res.json();
    ok(b.r === 'apac', '回里 r === apac');
    ok(typeof b.t === 'number' && b.t > 0, '回里有毫秒时间 t');
    ok('colo' in b, '回里有 colo 字段（本机可能是 null）');
    ok(res.headers.get('access-control-allow-origin') === '*', '/p 带 CORS');
    ok(res.headers.get('cache-control') === 'no-store', '/p no-store');
    console.log('    apac →', JSON.stringify(b));
  }

  // 9 个区域都认
  {
    const regions = ['wnam', 'enam', 'sam', 'weur', 'eeur', 'apac', 'oc', 'afr', 'me'];
    let good = 0;
    for (const r of regions) {
      const res = await get('/p?r=' + r);
      const b = await res.json();
      if (res.status === 200 && b.r === r && typeof b.t === 'number') good++;
    }
    ok(good === regions.length, `9 个区域都回 { r, colo, t }（${good}/${regions.length}）`);
  }

  // 坏区域 → 400
  {
    const res = await get('/p?r=moon');
    ok(res.status === 400, '坏区域回 400');
    const b = await res.json();
    ok(b.error === 'bad_region', '坏区域回 { error: bad_region }');
    ok(res.headers.get('access-control-allow-origin') === '*', '400 也带 CORS');
  }

  // 少了 r → 400
  {
    const res = await get('/p');
    ok(res.status === 400, '没带 r 回 400');
  }

  // OPTIONS 预检
  {
    const res = await get('/p?r=apac', { method: 'OPTIONS' });
    ok(res.status === 204, 'OPTIONS 预检回 204');
    ok(res.headers.get('access-control-allow-origin') === '*', 'OPTIONS 带 Allow-Origin');
    ok((res.headers.get('access-control-allow-methods') || '').includes('GET'), 'OPTIONS 带 Allow-Methods GET');
  }

  // 没有的路径 → 404
  {
    const res = await get('/nope');
    ok(res.status === 404, '未知路径回 404');
  }

  console.log(`\n${fail ? '✗' : '✓'} ${pass} 过，${fail} 败`);
  await mf.dispose();
  process.exit(fail ? 1 : 0);
}

main().catch(e => { console.error(e); process.exit(1); });
