# 延迟探针 `probe/`（probe.cuven.us）

给 App 量到 Cloudflare 各代表区域的**往返延迟（RTT）向量**，用来做多节点三角测算、推设备的真实位置。

## 原理

Cloudflare 的 Durable Object 支持 `locationHint`，可以把一个对象钉在指定区域的机房附近。探针给 9 个代表区域各钉一个「回声」
Durable Object（`Probe`，按 `probe:<区域>` 命名）。App 挨个请求 `/p?r=<区域>`、各自计时往返，就得到到每个区域的 RTT。
Worker 自己不做任何耗时的事（量的是延迟），所以回得尽量小、尽量快。

区域键和 Cloudflare `locationHint` 一一对应，也和统筹会话 `analytics-geo.js` 里的 `DO_ANCHORS` 一致：

| 键 | 区域 | 键 | 区域 | 键 | 区域 |
| --- | --- | --- | --- | --- | --- |
| `wnam` | 美西 | `weur` | 西欧 | `oc` | 大洋洲 |
| `enam` | 美东 | `eeur` | 东欧 | `afr` | 非洲 |
| `sam` | 南美 | `apac` | 亚太 | `me` | 中东 |

`locationHint` 是「尽力而为」，不是保证：Cloudflare 会把对象放在离提示区域尽量近的机房，不一定正好是那个机房。

## 接口

所有响应都是极小的 JSON、`Cache-Control: no-store`，带 CORS（`Access-Control-Allow-Origin: *`，处理 `OPTIONS` 预检），App 可跨域直接请求。

### `GET /p?r=<区域>`

把请求转给钉在该区域的 Durable Object，DO 回：

```json
{ "r": "apac", "colo": "SIN", "t": 1797769805602 }
```

- `r`：区域键（原样回）。
- `colo`：DO 实际落在的 Cloudflare 机房三字码（IATA），用来看 `locationHint` 钉得准不准。
- `t`：DO 的毫秒时间戳（`Date.now()`）。

区域键不在白名单 → `400 { "error": "bad_region", "regions": [...] }`。

**App 怎么量**：对每个区域请求若干次、取**最小往返**。第一次请求含 DO 冷启动，而且 DO 冷启动时会自探一次所在机房（见下），
这一次往返偏大，取最小值天然把它排除掉。

> `colo` 怎么来的：请求里的 `cf.colo` 转进 DO 后是「客户端那侧的边缘机房」，9 个区域会是同一个，看不出 DO 落在哪。
> 所以 DO 在**冷启动那一下**用一个 `cdn-cgi/trace` 子请求探一次自己所在的机房，结果缓存在内存里；之后的热请求零额外耗时。

### `GET /health`

```json
{ "ok": true, "service": "cuven-probe" }
```

## 发布

```bash
CLOUDFLARE_API_TOKEN=… python3 probe/deploy.py            # 发布（第一次带上 DO 迁移、绑域名）
CLOUDFLARE_API_TOKEN=… python3 probe/deploy.py --check    # 只看线上状态，不改
```

- Worker 名 `cuven-probe`，Team 账户（`1a7818b1554ecbeefec7301f1c1bf8d9`），绑 `probe.cuven.us`（zone `cuven.us`）。
- Durable Object 迁移 `v1`：新建 SQLite 类 `Probe`（`new_sqlite_classes`）。
- `compatibility_date` 用 `2026-12-01`，`observability` 开。
- 不碰任何机密：探针只回时间戳和机房 colo，没有存储、没有口令。
- 云端会话里令牌走代理注入（`api.cloudflare.com` 已连，`Authorization: Bearer proxy-injected` 即可）。

## 本机测试

用 Miniflare 跑真的 Worker + DO（本机忽略 `locationHint`，但接口、路由、CORS 照跑）：

```bash
mkdir -p /tmp/probe-test && cd /tmp/probe-test
npm i miniflare@4
cp <仓库>/probe/{test.mjs,worker.js} .
node test.mjs worker.js
```

> 本机 Miniflare 的 workerd 支持的 compat date 比线上旧，`test.mjs` 里用 `2026-08-01`；线上发布照旧用 `2026-12-01`。
