# 8 云端后台：保管、监控、遥测、一起看的转发

接口照 `cloud-contract.md`，一个字段都不要改名；真的要改，先发消息给主会话。只动 `watch/`。**写好、在本机测好就行，绝对不上线**（不跑 `deploy.py`，不往 Cloudflare 写东西）。

## 先推一版能跑通的

会话 9、10 要拿你的 Worker 在本机（Miniflare）对接：先把路由、存取、转发的骨架写完推上去，再补监控、后台界面、细节。推上去时发条消息给主会话。

## 要做的

1. `ServerVault`（一个账户一个）、`ServerIndex`（一个）两个新的 Durable Object：迁移 v3，`new_sqlite_classes`；`watch/deploy.py` 里加绑定、迁移，`--check` 照旧只看。
2. 加密：整条服务器记录、监控拿到的片名、一起看借出去的那一份，都用 AES-256-GCM 存；钥匙从 Worker 的机密 `VAULT_KEY`（base64，32 字节）经 HKDF 按账户（房间）派生，附加数据写「用途 | 账户 | 服务器编号」，每次新的 nonce，存的格式带版本号（以后能换钥匙）。
   没有这个机密：保管、借用那几条接口回 503 `cloud_unavailable`，别的照常。`deploy.py`：线上没有 `VAULT_KEY` 才当场编一个放上去，不打印、不落盘；已经有的绝不覆盖（盖了就全读不出来）。解不开的当没有，不报 500。
3. 保管那几条接口、墓碑（只留编号和时刻）、`withdrawn`、上限、限次。
4. 监控（alarm）：照契约的次数和间隔。一个 alarm 管一个账户的全部服务器。
5. 遥测：存这个账户最近 200 条（只有契约里那几项，值都过白名单、截短），合计进 `ServerIndex`（按天，留 30 天）。
6. 后台界面的两条接口。
7. 一起看的借用：`share` 的验证、票、转发、收回、`x=1`、`media` 换集只收清单里的。
8. `watch/test.mjs` 每样都加用例（现在的全部照样要过）；`watch/README.md` 写清楚接口、存什么、存多久、怎么删、监控多久一次、上线时要的机密。

## 安全（逐条做到，逐条有测试）

- **地址**：只收 `http`、`https`；不收 IP 直接写的（v4、v6、十进制、八进制、十六进制、`[::ffff:…]`）、`localhost`、没有点的主机名、`.local` `.internal` `.lan` `.home.arpa` `.localhost`；不收 `cuven.us`、`cuven.online`、`workers.dev` 和它们的子域（免得绕回自己的服务）；不收地址里带用户名口令的、带 `#` 的。测试要连本机的假服务器：开一个只有测试时才有的开关（绑定里的变量，默认没有），`deploy.py` 不带它，并且有一条测试证明没有它时本机地址一律拒绝。
- **跳转**：一律 `redirect: 'manual'` 自己跟，最多 5 次，每一跳都重新过上面那一关；主机、端口、协议变了就去掉令牌和所有自家的头；https 不跟到 http。
- **`file` 白名单**：只许 `/Videos/<编号>/stream[.<扩展名>]`、`/Videos/<编号>/original[.<扩展名>]`、`/Items/<编号>/Download`（前面可以有 `/emby`），编号只有字母数字和连字符；查询只许 `static`、`mediaSourceId`、`container`、`tag`（不分大小写），值过字符白名单；`..`、`%2e`、`//`、反斜杠、换行一律拒。字幕的地址由后台自己拼。令牌放请求头，不放地址（Workers 的日志会记地址）。
- **转发**：只有 GET；只往上带 `Range`（过格式检查，只收一段）和 `If-Range`；回给对方的头只有契约里那几个，再加 `X-Content-Type-Options: nosniff`、`Content-Disposition: attachment`、`Content-Security-Policy: default-src 'none'; sandbox`、`Cache-Control: private, no-store`；不回对方服务器的 `Set-Cookie`、`Location`、`Server` 和正文里的错误。内容是 `text/html` 的当失败。不进 Cache API。
- **票**：32 字节随机，比对时长固定；绑在房间、设备那一条上；断开不作废（60 秒内能回来），离开、结束、收回、被顶掉就作废；每张票有次数和流量的上限（定个够放完一部 4K 的数），超了 429。
- **不外泄**：`publicRoom()`、`/info`、落地页、邀请卡、`adminView`、广播、错误、日志里都不能出现服务器的地址、名字、用户、令牌、编号。写一条测试：把整场一起看里所有客户端收到的、所有接口回的都收集起来，搜不到这几样。`console.*` 里不写它们。
- **同意**：没同意、已经关掉的，一台也不存、一次也不查、一部也不转发。关掉以后存储里搜得到的只剩 `withdrawn`。
- **请求体**：64 KB；JSON 太深、数组太长的拒；字符串都截短、去控制字符。
- **费用**：一个房间一天最多转发多少、一个账户最多几个房间在借：定上限，写进 README。
- **别人的服务器**：不密集请求、不重复登录、不扫、不冒充；`401` 就停。

写完自己当一回攻击者：按上面每一条试着绕（编码、大小写、超长、并发、重放、先验后换地址、慢速、断开重连），找到的补上、加成测试。汇报里列出试了什么。

## 事实（查过的）

- Workers 的 `fetch()` 到 IP 地址回 403（1003），解析到内网的主机回 530（1016），Cloudflare 自己的 IP 回 409（1024）；自定义端口能用（兼容日期 ≥ 2024-09-02）。兼容日期到了 2026-12-22 默认 `redirect` 是 `error`，所以要写明 `manual`。建议加兼容标志 `global_fetch_strictly_public`（核对它对现在的服务绑定没有影响）。
- 一次请求里同时等响应头的连接最多 6 个。
- 现在的 `whoami` 一定要带设备的 User-Agent 和 IP（不带会停用账户），别动。
- `createRoom` 先 `deleteAll()`；`accept()` 的键是 `<账户>:<设备>`；WebSocket 一条文字 ≤ 64000 字：`welcome` 里的 `share` 太长就只发正在放的前后各 30 集，换集时再补发。
- 登出：`POST <base>/Sessions/Logout`，带令牌。

## 测

`npm i miniflare@4`（装在仓库外面的临时文件夹），`node watch/test.mjs watch/worker.js`。假的 Emby 写在测试里（能回 206、302 到别的主机、401、慢、断）。再起一台真的 `emby` 和 `jellyfin`（`setup.sh emby jellyfin`），用测试开关连上，把「借出 → 转发一段 → 收回 → 令牌真的作废」走一遍。
