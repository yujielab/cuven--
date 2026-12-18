# 一起看：房间服务（watch.cuven.us，Worker `cuven-watch`）

在详情页按住「播放」，和好友在各自的设备上同时看同一部片。视频照旧各自从串流服务拉；这个服务只管房间：谁在、放到哪、聊天。

## 规则（用户定的）

- Cuven 自己的房间：邀请链接 + 6 位房间码，2 小时内有效，最多 8 人，都要登录 Cuven。
- 所有人都能控制：播放、暂停、拖动、±10 秒、下一集，谁按的大家都看到（「小明 暂停了」）。
- 有人缓冲：大家停下等他，最多 10 秒；等够了先放，他好了自己跳过去追上（每人 2 分钟内最多让大家等 3 次）。
- 开播、换下一集：大家先把片子准备好、停在起点，都好了（或者等够 10 秒）再同时开始，谁也不会错过开头。
- 文字聊天：最近 100 条留在房间里，后加入的人也能看到；10 秒内最多 5 条。
- 掉线 60 秒内回来不算离开；发起人可以结束（其他人接着自己看）。音轨、字幕各选各的；进度各存各的账户。
- 房间里的「一个人」是一台设备：同一个账户的 iPhone、iPad 可以一起进来（WebSocket 地址带 `?d=<设备编号>`），名字后面带上设备分开；
  发起人按账户认，发起人的哪台设备都能结束。

## 接口

| 路径 | 是什么 |
| --- | --- |
| `GET /w/<房间码>` | 分享出去的落地页：海报、谁邀请你、「在 Cuven 里打开」（`cuven://watch/<房间码>`）、房间码 |
| `POST /v1/rooms` | 建房（`{media}`），回 `{code, url, room}` |
| `GET /v1/rooms/<房间码>` | 房间信息（加入前的确认页用） |
| `GET /v1/rooms/<房间码>/ws` | WebSocket：同步和聊天 |
| `GET /v1/health` | 体检 |

都要 `Authorization: Bearer <账户令牌>`（落地页和体检除外）。认人是通过服务绑定问账户服务的 `/v1/me`，
并且原样带上设备的 User-Agent 和 IP：账户服务每次认人都过一遍风控，不带 User-Agent 会被当成「用脚本调接口」直接停用账户。

WebSocket 消息（`t` 是类型）：

- 客户端发：`hello{avatar?}`、`ping{c}`、`play|pause|seek{pos}`、`start{pos}`（等候室里开始）、`loaded{path}`（这一集准备好了）、
  `buffer{on,pos}`、`media{media}`（换集）、`chat{text}`、`bye`、`end`（发起人结束）。
- 服务器发：`welcome{you,room,members,state,chat,s}`、`state{state}`、`media{media,state,by}`、`member{ev,member}`（join / back / away / leave / buffer / ready）、
  `chat{msg}`、`pong{c,s}`、`ended{by}`、`error{code,message}`。
- `state` 是「在服务器时间 `at`（毫秒）时，停着 / 放着，在 `pos` 秒」；`cause` 说为什么（play、pause、seek、wait、start、media、resume、timeout），
  `timeout` 时 `late` 是还没好的人。客户端用 ping / pong 校出服务器时间，算出现在该在哪。

## 存储与费用

每个房间一个 Durable Object（SQLite 存储，WebSocket 休眠：没人说话时不计时长）。房间结束、到 12 小时、或者空了 10 分钟就自己删光。
没有 D1、KV、R2，没有密钥。

## 测试与发布

- 本地测试：Miniflare 跑真的 Worker 和 Durable Object（账户服务用替身），覆盖建房、加入、同步、缓冲等待、开播 / 换集一起准备、聊天、掉线重连、结束、满员。
- 发布：`CLOUDFLARE_API_TOKEN=… python3 watch/deploy.py`（第一次带上迁移 v1 并绑上 watch.cuven.us；`--check` 只看线上状态）。

App 这边：`ios/Cuven/Core/WatchParty.swift`（同步引擎）、`ios/Cuven/UI/WatchPartyViews.swift`（等候室、播放器上的胶囊和聊天面板）。
