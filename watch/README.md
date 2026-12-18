# 一起看：房间服务（watch.cuven.us，Worker `cuven-watch`）

在详情页按住「播放」：那颗胶囊原地变成「@」输入框，输对方的用户名或电子邮件发出邀请，然后在等候室里等对方进来、一起开始，
各自在自己的设备上同时看同一部片。视频照旧各自从串流服务拉；这个服务只管房间（谁在、放到哪、聊天）和邀请（收件箱）。

## 规则（用户定的）

- @ 邀请：用户名（账户服务里唯一，在「我的 › 个人资料 › 用户名」设置）或电子邮件。对方开着 Cuven 时顶上马上弹出，
  没开着的下次打开时补上（2 小时内有效）；账户服务另外发一封邀请邮件（同一个人 1 分钟内最多 3 封，退订过的不发）。
- 也可以发邀请链接（没有用户名的朋友）。房间码不给人看（用户要求「移除房间号概念」）：只在链接和程序里用。2 小时内有效，最多 8 人，都要登录 Cuven。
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
| `GET /w/<房间码>` | 分享出去的落地页：海报、谁邀请你、「在 Cuven 里打开」（`cuven://watch/<房间码>`）；不显示房间码 |
| `POST /v1/rooms` | 建房（`{media}`），回 `{code, url, room}` |
| `GET /v1/rooms/<房间码>` | 房间信息（加入前的确认页用） |
| `GET /v1/rooms/<房间码>/ws` | WebSocket：同步和聊天 |
| `POST /v1/rooms/<房间码>/invite` | @ 邀请（`{to}`：用户名或电子邮件）：账户服务认人、发邮件；记进房间的「已邀请」，推到对方收件箱 |
| `GET /v1/inbox/ws` | 收件箱 WebSocket（App 在前台时连着）：`invites`（连上时还有效的）、`invite`（新的）、`removed`（在哪台设备上处理了）；发 `dismiss{code}` 收起 |
| `GET /v1/health` | 体检 |

都要 `Authorization: Bearer <账户令牌>`（落地页和体检除外）。认人是通过服务绑定问账户服务的 `/v1/me`，
并且原样带上设备的 User-Agent 和 IP：账户服务每次认人都过一遍风控，不带 User-Agent 会被当成「用脚本调接口」直接停用账户。

WebSocket 消息（`t` 是类型）：

- 客户端发：`hello{avatar?}`、`ping{c,r?,d?}`（r：自己量到的来回毫秒；d：和房间时间线差多少毫秒，没在放时 null）、
  `play|pause|seek{pos,at?,id?}`（at：按下那一刻的服务器时间，5 秒前到 0.5 秒后之间才信；id：这一下的编号，原样带回）、`start{pos}`（等候室里开始）、`loaded{path}`（这一集准备好了）、
  `buffer{on,pos}`、`media{media}`（换集）、`chat{text}`、`bye`、`end`（发起人结束）。
- 服务器发：`welcome{you,room,members,invited,state,chat,s}`、`invited{member,by}`（有人被邀请了）、`state{state}`、`media{media,state,by}`、`member{ev,member}`（join / back / away / leave / buffer / ready）、
  `chat{msg}`、`pong{c,s,sync}`（sync：别人和房间差多少毫秒）、`ended{by}`、`error{code,message}`。
- `state` 是一条时间线「从服务器时间 `at`（毫秒）起，停着 / 放着，从 `pos` 秒开始」；`cause` 说为什么（play、pause、seek、wait、start、media、resume、timeout），
  `timeout` 时 `late` 是还没好的人；`seq` 每次加一（客户端丢掉过时的），`id` 是引起它的那一下操作。
- 同步（用户要求「一按就生效、双方毫秒级同步」）：放着的时间线用按下那一刻（客户端带来的 `at`），不是服务器收到的时刻；
  开播、换集、缓冲好了（resume / timeout）不是收到就放，`at` 定在将来（最慢那台单程 + 120 毫秒，150～800 毫秒），大家停在同一格、到点同时放。
  客户端校时取来回最快的那一次；跟上别人时先精确跳到「稍后某个时刻该在的那一格」再到点开播，放着时差一点点就微调速度（最多 5%）追平。
  状态先发再存（播放状态不用等写盘确认）。

## 存储与费用

每个房间一个 Durable Object（SQLite 存储，WebSocket 休眠：没人说话时不计时长）。房间结束、到 12 小时、或者空了 10 分钟就自己删光。
每个账户一个收件箱（WatchInbox）：心跳由运行时直接回（不叫醒它），过期的邀请自己清掉。
没有 D1、KV、R2，没有密钥。

## 测试与发布

- 本地测试：`node watch/test.mjs watch/worker.js`（Miniflare 跑真的 Worker 和 Durable Object，账户服务用替身）：建房、加入、同步（编号、回声、按下的时刻、
  定在将来的一起开始、大家差多少）、缓冲等待、
  开播 / 换集一起准备、聊天、掉线重连、同账户多设备、@ 邀请与收件箱、结束、满员。
- 发布：`CLOUDFLARE_API_TOKEN=… python3 watch/deploy.py`（迁移 v1 → v2 加收件箱；`--check` 只看线上状态）。
  @ 邀请要账户服务先有 `/v1/people/find`、`/v1/watch/invite` 和用户名（账户服务不在这个仓库）。

App 这边：`ios/Cuven/Core/WatchParty.swift`（同步引擎）、`ios/Cuven/UI/WatchPartyViews.swift`（等候室、播放器系统控件里 3D 按钮旁的「一起看」按钮和聊天面板）。
