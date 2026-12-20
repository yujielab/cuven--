// probe.cuven.us — 延迟探针服务（给 App 量到 Cloudflare 各区域的往返延迟 RTT）。
//
// 用途：App 要量自己到 Cloudflare 9 个代表区域的 RTT 向量，再用多节点三角测算推真实位置。
// 办法：用 Durable Object 的 locationHint 把一个「回声」对象钉在每个区域，App 挨个请求、各自计时往返。
// Worker 自己不加任何耗时（量的是延迟），响应极小、no-store、带 CORS，App 跨域直接请求。
//
// 区域键（和统筹会话 analytics-geo.js 里 DO_ANCHORS 一致，也是 Cloudflare locationHint 支持的值）：
//   wnam 美西 · enam 美东 · sam 南美 · weur 西欧 · eeur 东欧 · apac 亚太 · oc 大洋洲 · afr 非洲 · me 中东
//
// 接口
//   GET /p?r=<region>   把请求转给钉在该区域的 Durable Object（PROBE），DO 回 { r, colo, t }
//                       r：区域键；colo：DO 实际落在的 Cloudflare 机房三字码（看 locationHint 钉得准不准）；
//                       t：DO 的毫秒时间。区域键不在白名单 → 400。
//   GET /health         { ok:true, service:'cuven-probe' }
//   OPTIONS *           CORS 预检
//
// Durable Object `Probe`：只回时间戳和自己所在 colo，不读写存储、不常驻、不耗 CPU（普通 fetch，不用 WebSocket）。
// colo 用一次性的 cdn-cgi/trace 探得（请求 cf.colo 转进来是「客户端那侧的边缘机房」，各区域会是同一个，
// 没法看出 DO 落在哪）：只在 DO 冷启动那一下探一次，缓存在内存里，之后的热请求零额外耗时（冷启动那次本来就是
// 要丢掉的离群值）。App 对每个区域多请求几次、取最小往返，天然把这次开销排除掉。

const REGIONS = ['wnam', 'enam', 'sam', 'weur', 'eeur', 'apac', 'oc', 'afr', 'me'];

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Methods': 'GET, OPTIONS',
  'Access-Control-Allow-Headers': '*',
  'Access-Control-Max-Age': '86400',
};

// 极小、no-store、带 CORS
const json = (data, status = 200) =>
  new Response(JSON.stringify(data), {
    status,
    headers: { 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store', ...CORS },
  });

// 探自己所在的机房三字码：从 DO 里发一个子请求，cdn-cgi/trace 回的 colo 就是这次子请求的服务机房，也就是 DO 自己在的机房。
async function detectColo() {
  try {
    const res = await fetch('https://cloudflare.com/cdn-cgi/trace', { cf: { cacheTtl: 0 } });
    const m = (await res.text()).match(/^colo=(.+)$/m);
    return m ? m[1].trim() : null;
  } catch {
    return null;
  }
}

export class Probe {
  constructor(state, env) {
    this.state = state;
    this.env = env;
    this.coloP = undefined; // 缓存「探 colo」的 Promise：只探一次，所有请求共用
  }

  async fetch(request) {
    const r = new URL(request.url).searchParams.get('r') || '';
    if (this.coloP === undefined) this.coloP = detectColo();
    const colo = await this.coloP;
    return json({ r, colo, t: Date.now() });
  }
}

export default {
  async fetch(request, env) {
    if (request.method === 'OPTIONS') return new Response(null, { status: 204, headers: CORS });

    const url = new URL(request.url);

    if (url.pathname === '/health') return json({ ok: true, service: 'cuven-probe' });

    if (url.pathname === '/p') {
      const r = url.searchParams.get('r') || '';
      if (!REGIONS.includes(r)) return json({ error: 'bad_region', message: '未知区域', regions: REGIONS }, 400);
      // 把回声对象钉在该区域：每个区域一个固定命名的 DO，locationHint 让它落在对应区域
      const id = env.PROBE.idFromName('probe:' + r);
      const stub = env.PROBE.get(id, { locationHint: r });
      return stub.fetch(new Request('https://probe/do?r=' + r));
    }

    return json({ error: 'not_found' }, 404);
  },
};
