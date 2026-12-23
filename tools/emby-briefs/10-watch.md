# 10 App：Emby / Jellyfin 的影片也能一起看

接口照 `cloud-contract.md`「一起看借用服务器」。规矩先读 `watch/README.md`。后台归会话 8，同意归会话 9（用 `ExternalCloud.shared.consent()`，起点里是占位的：先当它回 true 来写和测，别改那个文件）。

## 必做

1. **入口**：外接的电影、剧集（Emby / Jellyfin）详情页按住「播放」也能邀请（`WebDetail` 的 `inviteAction` / `watchInvite` 现在对外接的回 nil；`hostAndInvite` 开头那句拒绝去掉）。
   - 片库里有同一部的：用片库的，走老办法。
   - WebDAV、家庭视频、音乐视频、光盘镜像、只能靠服务器转码的：没有入口（或者说「无法一起看这部影片。」，照现在的写法）。
   - 先 `consent()`，没同意就停在那儿。只在家里连得上的地址（IP 直接写的、`.local`…）直接说「无法一起看这部影片。此服务器只能在本地网络中使用。」，不去建房。
2. **借出去**（新文件 `External/ExternalShare.swift`）：在自己的服务器上另外登录一次（设备名「Cuven 一起看」，编号 `<本机编号>-watch`，口令从钥匙串取；没存口令的说要重新登录），令牌只交给房间，不落盘；取正在放的那一季每一集的条目、媒体源、文件名、大小、字幕，凑成 `share`（一次 `episodes`，一次取流信息问正在放的那一集；别每集都问一遍 PlaybackInfo：`file` 用 `/Videos/<编号>/stream.<封装>?static=true&MediaSourceId=…` 自己拼）。
   建房时一起交；换季时 `PUT …/share`。错误各有一句中文：连不上「Cuven 云端无法连接此服务器，无法一起看。」、对不上、被拒、要更新。
   一起看结束、离开、App 被杀掉以后再打开：自己也登出一次那个令牌（后台登出失败时兜底）。
3. **跟着放**（没有这台服务器的人）：`welcome.share` / `share` 收下来只放内存；`ext:` 开头的路径在清单里 → 拼一个 `ExternalStore.Opened`（`client: nil`，`ExternalStream.url` 指到 `…/film/<n>`，`headers` 带票，字幕指到 `…/subs/<k>`），后面换封装、解码、字幕清洗全走现成的外接播放那条路。
   票只发给 `Backend.watchBase` 这个主机（`ExternalHTTP` 跳转时去头的规矩要管得住它）。票作废（401 / 403）→ 等新的票，或者说「一起看已结束。」。429 / 502 照外接服务器忙时的办法等。
   自己也有这台服务器、连得上的：照自己的账户直接放。连不上再退到借的。
4. **不留痕**：借来放的不写进「继续观看」、不进想看、不记下载、不往任何服务器报进度、片名不进遥测。主人自己照常。
5. **同步引擎**：`attached(player:item:request:)` 里外接影片一律离开的那句放宽；换集（`media`）只认清单里的；`request(for:)`、`wireTitle`、`displayTitle`、`catchUpEpisode`、`withQueue`、`startPoint` 对 `ext:` 的路径都要对；客人那边「下一集」从清单里来。`media.poster` 只放 TMDB 或 Cuven 的地址，别的不写。邀请卡、加入页照样有片名和海报。
   WebSocket 地址带 `x=1`。对方 App 太旧时后台会回 `update_required`：显示它那句。
6. **开播要快**：客人那边先把索引读好再说「准备好了」（`loaded`）；外接影片起播比片库慢，`LOADING` 时的等待照 README 的规矩，不另起一套。
7. 等候室、播放器里的「一起看」面板、投到电视、画中画、锁屏、断线重连，外接的影片都要和片库的一样。

## 测

`tests/ios/watch.mjs`、`tests/watch-sim.mjs`（同步引擎的模拟）加外接影片的用例：借出、收下、换集、换季、收回、断线重连、票作废、自己有这台服务器、旧版 App。会话 8 推了以后用它的 `watch/worker.js` 在 Miniflare 里真的连一遍（`watch/test.mjs` 看怎么起）。隐私：发给后台的除了 `share` 那一项，任何地方都没有服务器地址和令牌；日志、诊断里也没有。
