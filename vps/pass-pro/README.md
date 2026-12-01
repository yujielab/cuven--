# Cuven Pass Pro：加速节点（Worker → VPS → 用户）

Cuven Pass Pro 是 iOS App 播放影片时的**入口优选**，全自动、没有开关：App 在几个入口里实测，挑最快的那个放片。

| 入口 | 是什么 | 在哪里配 |
| --- | --- | --- |
| 普通线路 | 直连 Stream Worker（`stream.cuven.online`） | — |
| Cloudflare 优选入口 | 绑在同一个 Worker 上的其他主机名（现在是 `edge1` / `edge2.cuven.online`） | Worker 变量 `EDGE_HOSTS`；运行时配置的 `pass.edges` |
| 加速节点 | VPS 上的 nginx，只转发影片、把分段缓存在本机磁盘（**本目录**） | 运行时配置的 `pass.nodes`（App 自带 `pass.cuven.us`） |

本目录只管第三种：一条命令在 VPS 上装好加速节点。前两种的部署见总 [README](../../README.md)「优选入口与运行时配置」一节。

- **走选中入口的**：HLS 主列表、二级列表、分段，以及直链（`/stream/`）。
- **照旧直连 Worker 的**：资料、签名、请求这些接口。节点不转 `/api/*`（只转测速用的 `/api/edge/ping`）。

**节点为什么可能更快：**
- **线路**：VPS 到用户这一段可以选线路好的机房（比如 CN2 / 优化线路），跨网和晚高峰可能比 Cloudflare 边缘稳。
- **缓存**：分段缓存在节点的磁盘上。看过的片子再看、拖回去重看、别人看同一部，都从节点直接出，不再回源，Worker 也少做 MKV → HLS 的现场重封装。
- 快不快由 App 实测决定：测出来不如直连，就不会选它。

**为什么不用改 Worker：** Worker 的签名只盖路径、不盖主机名（v14 起的设计），同一条地址换成节点的主机名照样有效。

## 装

1. **DNS**：加一条 A 记录 `pass.cuven.us` → VPS 的 IP，必须是「仅 DNS」（Cloudflare 灰云）。开成橙云的话，流量又绕回 Cloudflare，节点白装。
2. **在 VPS 上（root）运行：**

   ```sh
   curl -fsSL https://raw.githubusercontent.com/yujielab/cuven--/main/vps/pass-pro/install.sh | bash -s -- pass.cuven.us
   ```

   完整参数：`bash install.sh <域名> [上游，默认 https://stream.cuven.online] [缓存上限，默认 30g] [证书邮箱，可不填]`

   脚本依次：
   1. 装 nginx、certbot（只支持 Debian / Ubuntu）。
   2. 写好配置（见下面「节点只做什么」）。
   3. 签 Let's Encrypt 证书（webroot 验证，80 跳 443，续期后自动 reload）。
   4. `ufw` 开着的话放行 80 / 443。
   5. 最后自检两条：
      - `https://pass.cuven.us/__pass/ping`：节点自己。
      - `https://pass.cuven.us/api/edge/ping?b=0`：节点 → Worker 这一条，要回 200。

   可以重复跑：改了参数再跑一遍就是更新，已经签好的证书不会丢。
   域名没指到这台机器时，脚本会提示（多半是 A 记录没改，或开着橙云）。
3. **App 这一边不用做任何事**：`pass.cuven.us` 是 App 自带的节点，装好以后就会参加下一轮优选。
   脚本最后会提示把域名写进 Stream Worker 的 `APP_RUNTIME` → `pass.nodes`：这一步只有新加的节点要做（见下面「加节点、换节点、撤下节点」），`pass.cuven.us` 是自带的不用写。账户页里没有手动开关，App 自动测速、选线路。

节点只占 80 / 443，同一台 VPS 上的其他服务（比如传输用的 rclone）不受影响。

## 加节点、换节点、撤下节点

节点表是运行时配置的一部分：Stream Worker 的 `/api/app/runtime`（v25.7 起，`handleAppRuntime`）。
改 Worker 变量 `APP_RUNTIME`（一整段 JSON）就能下发，不用改代码、不用重新部署；没设时回默认那份 `{"version":1,"pass":{"nodes":["pass.cuven.us"]},…}`。

```json
{"version": 2, "pass": {"nodes": ["pass.cuven.us", "pass2.cuven.us"]}}
```

- 每次改内容都把 `version` 加 1（App 据此显示「已更新到第 N 版」或「已是最新」）。
- `"nodes": []`：不要加速节点（VPS 出问题时远程撤下）。没有 `pass` 或 `nodes` 键：用 App 自带的 `pass.cuven.us`。
- `pass.edges` 可以额外下发 Cloudflare 优选入口。
- App 只认 `cuven.us` / `cuven.online` 下面的主机名，端口只能是 Cloudflare 认的 443 / 2053 / 2083 / 2087 / 2096 / 8443。下发错了也不会把影片送去别处；写的全都不能用时退回自带的那个。
- `APP_RUNTIME` 是整份替换：没写 `compat` 时，兼容性组件用 App 自带的上限。JSON 写坏了，或者没有 ≥ 1 的整数 `version`，Worker 照旧回默认那份。
- 什么时候生效：用户在账户页「网络」或「兼容性」里点「获取软件更新」时马上取；打开账户页时离上次超过一天，也会在后台取一次。
  节点表一变，App 就扔掉旧的优选结果、马上重选（播放器开着时等它关了）；正在用的入口不在新表里时，先回普通线路。

## 节点只做什么

| 路径 | 处理 |
| --- | --- |
| `/hls/` | 转给 Worker。缓存跟着 Worker 的缓存头走：主列表、`info.json` 是 `no-store`，不缓存；二级列表、分段是 `max-age=86400`，缓存一天 |
| `/stream/` | 直链。大文件按 4 MB 一片取、一片一片缓存，拖进度条只补那几片。缓存键只认 `path`（和 `safari`）参数，不认每次换的签名，同一部片谁来看都命中同一份 |
| `/api/edge/ping` | 测速、健康检查，转给 Worker，不缓存 |
| `/__pass/ping` | 节点自己活着没有（不回源） |
| 别的 | 一律 404。不是开放代理，上游是写死的 |

缓存规则：
- 缓存在 `/var/cache/cuven-pass`，上限默认 30 GB，7 天没人看的会清掉。
- 同一片同时有人要，只回源一次（cache lock）。
- 上游出错时，有旧的先用旧的。
- 响应头 `X-Cuven-Pass: HIT / MISS` 表示是不是从缓存出的；回源时带 `X-Cuven-Pass: 1.0` 请求头（脚本版本）。

> 现在 Stream Worker 没设 `AUTH_SECRET`（App 直连接口过不了它的门，见总 README 的上线检查清单），直链按路径缓存和直连一样是公开的。
> 以后开了签名，缓存里的直链在 7 天内不再验签；要严格就把 `install.sh` 里 `/stream/` 那一段的 `proxy_cache_key` 加上 `$arg_sig`。

## App 那一边（`ios/Cuven/Core/PassPro.swift`）

**怎么选：**
1. **候选**：普通线路 + `/api/edge` 列出的入口（问到了记 6 小时，问不到 1 分钟后再问）+ 下发的 `pass.edges` + `pass.nodes`。最近出过错的先不测。
2. **延迟**：所有候选同时请求 `/api/edge/ping?b=0`，各两次取快的，3 秒不回的不要。问的是经入口转到 Worker 的那一条，节点自己活着、到 Worker 不通也算不通。
3. **速度**：延迟最低的三个一个接一个真下一段（Wi‑Fi 每个最多 1 MB；按流量计费的网络、或延迟 300 ms 以上时 256 KB）。快 8% 以上才算更快，差不到 8% 的看延迟。
4. **记住**：结果按网络类型（Wi‑Fi / 有线 / 蜂窝，带不带计费）记在本机，6 小时内同一种网络直接用。过期或换了网络时先照用，后台重选（换网络后等 12 秒稳下来再看）。整轮排名留在内存里，入口出错时直接换次优的。

**不打扰：** 播放器开着时只 ping、不测速，测到一半的那一轮停下，关了再测。没有出错催的话 5 分钟最多测一轮。一个都 ping 不通时回普通线路。

**播放时：**
- 播放前确认选中的入口能用：5 分钟内确认过就不再问，没确认过最多等 2.5 秒。不通就这一次走普通线路，并把它记坏。
- 经入口取 `info.json` 没拿到 Worker 的回答：记坏这个入口，马上改问普通线路。
- 播放中入口出错（起播失败、播到一半断了，而网络是通的）：这个入口 10 分钟内不用、不参加优选。播放器从当前位置换到上一轮排名里次优的入口，没有就是普通线路；1 分钟后重新优选。
- 2 分钟内卡顿 3 次：问有没有别的能用的线路，有就从当前位置换过去（5 分钟最多换一次）。
- 签名接口（`/api/stream-sign`）直连问不到时，改问 Cloudflare 优选入口。加速节点不算，因为它不转 `/api/*`。

**在哪儿看得到：** 「账户与设置 › 播放 › 播放器诊断」选「基本」，播放时画面左上角的「片源」一行写着 `直连`、`入口 edge1.cuven.online` 或 `加速节点 pass.cuven.us`。
账户页不再有 Pass Pro 的开关、节点状态和测速对比（用户要求移除，改为全自动）。

## 现状与限制

- App 自带、Worker 默认下发的节点都只有 `pass.cuven.us`。节点不通时 App 自动不选它，不影响播放。
- 只有 iOS App 用加速节点。网页版只在 Cloudflare 入口（`EDGE_HOSTS`）之间实测，Windows 版直连 `stream.cuven.online`。
- 安装脚本只支持 Debian / Ubuntu；证书靠 80 端口的 webroot 验证，80 要能从外面访问。
- nginx 没有 slice 模块时，直链只转发、不缓存（HLS 照常缓存），脚本会提示。机器没有 IPv6 时不监听 `[::]`。
- 节点上游写死在配置里（默认 `stream.cuven.online`），换上游要带参数重跑脚本。

## 卸载

```sh
rm /etc/nginx/conf.d/cuven-pass.conf /etc/nginx/snippets/cuven-pass-proxy.conf
systemctl reload nginx
rm -rf /var/cache/cuven-pass
```

App 这一边：在 `APP_RUNTIME` 里把 `pass.nodes` 设成 `[]`、`version` 加 1；不改也行，节点不通时 App 自动走别的入口。
