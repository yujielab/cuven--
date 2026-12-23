# Cuven 云端和外接服务器：会话 8（后台）、9（App 同步）、10（App 一起看）共同照着写的接口

## 用户定的

- 「允许后台监控 用户的emby和其他第三方服务器」「允许用户授权第三方服务器遥测和同步数据到Cuven云端储存」
- 「允许emby库也有一起看 允许用户分享emby库凭证和一起看的影片地址给Cuven后台」：只给 Cuven 后台，**不给一起看的其他人**。
- 「一键同意不要分很多」：只问一次；点一下「同意」，同步、遥测、后台监控、一起看就全部打开，对现在的、以后加的服务器都算数。「我的服务器」里只有一个开关；关掉就把云端存的全部删掉。
- 上线之前主会话会先问用户。所以后台没上线（接口 404 / 503）时，App 要安静地照常工作，过后再试。

## 什么放在哪儿

| 数据 | 放哪儿 |
| --- | --- |
| 服务器：地址、线路、用户名、密码、令牌、挑过的库；监控结果；这个账户最近的遥测 | 房间服务 `cuven-watch` 新加的 Durable Object `ServerVault`（一个账户一个，名字 `vault:<账户编号>`）。整条记录 AES-256-GCM 加密后存 |
| 同意的那一刻；外接影片看到哪儿、想看、拿掉的 | 账户服务已有的 `/v1/data/external`（照 `Core/CloudSync.swift` 的办法：版本、409 合并；后端不用改） |
| 全体的合计：几个账户、几台服务器、哪一种、哪个版本、在线没有、出了哪些错 | 新加的 Durable Object `ServerIndex`（只有一个，名字 `servers`）。后台界面看它 |
| 一起看借出去的那一份 | 房间自己的 `WatchRoom`，加密存；一结束就删 |

接口都在 `https://watch.cuven.us`（App 用 `Backend.watchBase`），`Authorization: Bearer <账户令牌>`，认人照现在的 `whoami`。出错 `{error, message}`，message 是给人看的中文（英文在 App 里换）。时间一律整毫秒。
服务器的编号 `id` 就是 App 的 `ExternalServer.id`（8 位十六进制）。

## 服务器保管（ServerVault）

- `PUT /v1/servers`　`{"consent":{"version":1,"at":<毫秒>}}` → `{"ok":true}`。记下同意。以前关掉过（`withdrawn`）而且比这次的 `at` 晚的：409 `withdrawn`。
- `PUT /v1/servers/<id>`　一台服务器，整条盖掉：
  ```json
  {"kind":"emby|jellyfin|webdav","name":"…","base":"https://…","lines":[{"base":"…","name":"…","trusted":"…"}],"username":"…","password":"…","token":"…",
   "userId":"…","serverId":"…","version":"4.10.3.0","trusted":"<证书指纹>","roots":[{"id":"…","name":"…","type":"movies"}],"added":<毫秒>,"updated":<毫秒>,"lan":false}
  ```
  → `{"ok":true}`。没同意过：403 `consent_required`（带 `withdrawn`）。比存着的旧（`updated` 小）：409 `older`。比墓碑旧：409 `removed`。
  可空的都可以不写。`lan:true` = 只有家里连得上的（IP 直接写的、`.local`、没有点的主机名、10/172.16/192.168 这些），云端不去查。
- `DELETE /v1/servers/<id>?at=<毫秒>`　移除一台：内容当场删，只留「编号 → 时刻」，别的设备看到了也移除。
- `GET /v1/servers`　→
  ```json
  {"consent":{"version":1,"at":0},"withdrawn":null,
   "servers":[{"id":"ab12cd34","kind":"emby","name":"…","updated":0,
     "status":{"state":"up|down|signin|blocked|lan|unknown","since":0,"checked":0,"ms":120,"version":"4.10.3.0"},
     "news":[{"key":"123","kind":"movie|show","tmdb":603,"title":"…","year":1999,"added":0}]}],
   "removed":{"ef56ab78":0}}
  ```
  没有地址、用户名、口令。App 平时、后台刷新只问这一条。
- `GET /v1/servers?secrets=1`　换设备恢复时用：每台再带上 PUT 时的全部内容，**但不给 `token`**（新设备拿用户名、密码自己登录，在服务器上算另一台设备）。一个账户一天最多 10 次，超了 429。
- `DELETE /v1/servers`　关掉：监控停下、正借出去的一起看收回、存的全部删掉，只留 `withdrawn` 的时刻。→ `{"ok":true,"withdrawn":<毫秒>}`。做过一遍再来照样回成功。
- `POST /v1/servers/events`　遥测，一次最多 50 条，回 204：
  ```json
  {"app":"<版本>","events":[{"server":"ab12cd34","kind":"emby","version":"4.10.3.0","at":0,"what":"login|browse|open|play|download","ok":true,"ms":840,
    "code":"<ExternalError.code>","how":"direct|remux|engine|server","container":"mkv","video":"hevc","audio":"truehd"}]}
  ```
  没有片名、文件名、地址、用户名。没同意过：403。

上限：一个账户 20 台、一台 10 条线路、200 个库；请求体 64 KB；写一天 200 次。

## 后台监控

- `ServerVault` 用自己的 alarm：每台 6 小时一次（错开），一次最多 2 个小请求；`lan` 的不查。先 `GET /System/Info/Public`（在不在线、版本、多少毫秒），在线、有令牌、是 https 的，再问最新加入的 20 部（电影、剧，只要编号、TMDB、片名、年份、加入时间）；WebDAV 只看有没有人应（`PROPFIND` `Depth: 0`，401 也算在线，不带口令）。
- http 的服务器只查在不在线，不带令牌。
- 401：记 `signin`，不再用这个令牌，不拿密码去登录（会锁账户），等 App 交新的来。403、人机验证：记 `blocked`，下次隔 24 小时。连不上：1、3、6 小时后再试，后来都是 6 小时一次。
- 30 天没有 App 来过的账户停下，来了再接着。
- 请求报自己的名字（`User-Agent: CuvenMax-Cloud/1`，Emby 的那几个头照 App 的写法，设备名「Cuven 云端」），不冒充别的。
- 只在手机家里连得上的（`lan`）由 App 自己在后台刷新里看一眼。
- App 不收推送：回到前台、后台刷新时来拿，新加入的发本机通知。

后台界面（控制台在另一个不公开的仓库，这里只给接口），带 `X-Watch-Admin`（现在的 `adminOK`）：
- `GET /v1/admin/servers` → `{"accounts":n,"servers":n,"kinds":{"emby":n},"states":{"up":n},"versions":[{"kind":"emby","version":"4.10","count":n}],"errors":[{"kind":"emby","version":"4.10","what":"play","code":"http 502","count":n}],"checked":<毫秒>}`
- `GET /v1/admin/servers/<账户编号>` → 这个账户的每台：种类、版本、状态、毫秒、什么时候起、上次查的时间、最近的错误码和次数。
- 两条都**没有**地址、服务器名、用户名、口令、令牌、片名。

## 一起看借用服务器（Emby / Jellyfin；WebDAV 不做）

发起的人的 App 在自己的服务器上**另外登录一次**（设备名「Cuven 一起看」，设备编号 `<本机编号>-watch`），把这个令牌交给房间；一起看结束时后台把它登出。

- `POST /v1/rooms`　`{"media":{…},"share":{…}}`：`share` 可有可无，有的话先验过才建房。
  ```json
  "share":{"consent":1,"server":{"kind":"emby","base":"https://…","serverId":"…","userId":"…","token":"…"},
   "items":[{"path":"ext:ab12cd34/123","item":"123","source":"mediasource_123","file":"/Videos/123/stream.mkv?static=true&MediaSourceId=mediasource_123",
             "name":"….mkv","container":"mkv","size":0,"duration":0,"subs":[{"index":3,"ext":"ass","lang":"zh-Hans","name":"简体"}]}]}
  ```
  `items`：正要放的那部，剧集是这一季的全部（最多 200 条）。`file`：App 自己取流得到的地址去掉前面的 `base`、去掉令牌；后台只认白名单里的写法。
- `PUT /v1/rooms/<房间码>/share`　只有发起人：换一份（换季）。`DELETE` 同一条：收回。
- 验不过的：`share_unreachable`（云端连不上：只在家里、IP 直接写的、自签证书）、`share_mismatch`（那边不是这台服务器）、`share_refused`（401、403）、`share_invalid`、`consent_required`。
- WebSocket 地址多带 `x=1` 表示「这个 App 会放借来的影片」。房间里有借来的、没带 `x=1` 的：连上就回 `error{code:"update_required",message:"请先更新 Cuven，再加入这次一起看。"}` 然后断开。
- `welcome` 多一项（换了以后单独发 `share{share}`；收回是 `share{share:null}`）：
  ```json
  "share":{"ticket":"<43 个字>","items":[{"n":0,"path":"ext:ab12cd34/123","name":"….mkv","container":"mkv","size":0,"duration":0,"subs":[{"n":0,"ext":"ass","lang":"zh-Hans","name":"简体"}]}]}
  ```
  `ticket` 每个连着的设备各一张，离开、结束、收回就作废。**里面没有服务器的地址、编号、令牌；别的消息、落地页、邀请、后台测试的视图里也都不能有。**
- `GET /v1/rooms/<房间码>/film/<n>`、`GET /v1/rooms/<房间码>/film/<n>/subs/<k>`　带 `X-Watch-Ticket: <票>`、`Range`。后台拼地址、带令牌去取，一边收一边转出去，不留存。回 200 / 206 / 416 和 `Content-Length` `Content-Range` `Accept-Ranges` `ETag`，类型一律 `application/octet-stream`（字幕 `text/plain`）。服务器说 404 / 429 / 5xx 照样回；别的一律 502 `share_failed`，不带服务器的原话。
- `media{media}`（换集）里的 `path` 是 `ext:` 开头的，要在 `items` 里才收。`media.poster` 只收 `https://image.tmdb.org/` 和 Cuven 自己的地址，别的丢掉。
- 发起人点了离开、结束，房间到期、空了：令牌登出（`POST /Sessions/Logout`），借来的内容当场删，票作废。发起人只是掉线、锁屏的不收回。

App 这边：
- 自己也有这台服务器的（`ext:` 后面的编号一样、连得上）用自己的账户直接放，不走云端；没有的走上面的接口。
- 片库里有同一部的，一起看就用片库的（老办法），不借服务器。
- 借来放的不进自己的「继续观看」，不写进度，不报给服务器。
- 家庭视频、音乐视频不能一起看。
