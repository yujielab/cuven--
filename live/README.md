# Cuven 直播转播（live.cuven.us）

用户要求（2026-12-15）：「帮我在 Cuven Max 中添加 IPTV 源提供的节目或流媒体」「自研转播，支持尽可能多的 iptv」「转播服务通过 cloudflare worker」。

一个很小的 Worker（`worker.js`），只做一件事：把 IPTV 的 HLS 直播转给 App。

```
App（只有开通了直播的账户）
  → security.cuven.us  POST /v1/live/play { id }   频道表、源、账号都在账户服务（私有仓库）
  ← 最多 4 个地址：https://live.cuven.us/v/<通行证>/index.m3u8（按好坏排，放不了 App 自己换下一个）
  → live.cuven.us（本目录）：解开通行证 → 带上源站要的 User-Agent / Referer 去取 → 播放列表里的地址全换成自己的
  → 源站（Free-TV、iptv-org 的公开台，或者控制台里加的 M3U / Xtream / 单条地址）
```

- **通行证**：AES-GCM 加密的 `{ u: 源站地址, a: User-Agent, r: Referer, e: 过期时间（秒） }`，钥匙是机密 `LIVE_KEY`
  （32 字节，base64url；账户服务那边是同一把）。解不开回 403，过期回 410。App 只看得到 live.cuven.us 和一串加密的字，
  源站地址和 Xtream 的账号密码都看不到，也改不了（不是开放代理）。
- **播放列表**：不管扩展名和 content-type，看开头是不是 `#EXTM3U`。是的话把每一个地址（子列表、分段、`EXT-X-KEY` / `EXT-X-MAP` /
  `EXT-X-MEDIA` / `EXT-X-PART` 这些 `URI="…"`）都换成这里的地址、各签一张通行证；相对地址按跳转以后的地址算。
  同一个分段在直播列表里会反复出现，签过的记在内存里。
- **分段、密钥、init**：原样转过去，带上 Range（`EXT-X-BYTERANGE` 的流也能放），`cache-control: private, max-age=30`。
- **CORS**：`*`（以后网页版用 hls.js 也能直接放）。
- **做不到的**：Worker 里跑不了 FFmpeg，所以要转码的流（MPEG-2 视频这类）、TS 直链、RTMP / RTSP 放不了——账户服务不会把它们给 iPhone。

## 部署

```sh
cd live
npx wrangler secret put LIVE_KEY      # 和 cuven-security 的 LIVE_KEY 一样；不打印、不提交
npx wrangler deploy                   # Worker cuven-live，自定义域名 live.cuven.us
```

## 本机测试

```sh
cd live && npx wrangler dev --port 8788 --inspector-port 9231   # .dev.vars 里放 LIVE_KEY（不提交，见 .gitignore）
```

账户服务那边（私有仓库）`LIVE_BASE=http://127.0.0.1:8788`、同一把 `LIVE_KEY`，再跑它的 `scripts/live-e2e.mjs`：刷新源、体检、
开通账户、频道表、Apple 的测试流（子列表、`EXT-X-MEDIA`、`EXT-X-MAP`、Range）、一个真实直播台的分段、乱写的通行证。
本机的 wrangler dev 会把请求的主机名报成 live.cuven.us，改写出来的地址也是它，测试里换回 127.0.0.1:8788。
