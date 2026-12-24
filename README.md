# Cuven

Cuven 是一套私人影院。影片放在 Dropbox 里，一个 Cloudflare Worker 把它们变成 Apple 原生播放器能直接放的流：
MKV 在 Worker 里实时重封装成 fMP4 HLS，不转码，HDR10、HLG、杜比视界原样点亮。你可以在原生 iOS App「Cuven max」、
网页版或 Windows App 上看。片库里没有的影片，在 App 里点「请求添加」，系统会自动完成后面的事：从索引库挑版本、
PikPak 云下载、清洗、批量传进 Dropbox。传到以后，App 里就能直接播放。

**版权所有，保留所有权利。** 没有书面同意，任何人不得复制、修改、分发或使用本仓库的内容，见 [LICENSE](LICENSE)。

| 服务 | 地址 |
| --- | --- |
| 片库与播放（Stream Worker） | stream.cuven.online（优选入口 edge1 / edge2.cuven.online，加速节点 pass.cuven.us） |
| 网页版 | tv.cuven.us |
| 直播转播 | live.cuven.us（频道表、源、开通的账户在 security.cuven.us） |
| Cuven 账户、光学配对、云端同步 | security.cuven.us（Worker 源码不在这个公开仓库里；App、网页版、Windows 版都用它。旧的 check.cuven.us 2026-12-14 摘掉了域名，旧 Worker 和数据留着） |
| 请求添加 / 索引库 / 传输 | tj.cuven.us / lb.cuven.us / transfer.cuven.us |

## 组成

| 目录 / 文件 | 是什么 | 说明 |
| --- | --- | --- |
| `Stream_v25.js` | 主 Worker：Dropbox 代理、片库与元数据接口、`/stream` 直链、MKV → HLS、字幕、自带首页与 `/watch` 播放页 | 本文「Stream Worker」以下各节 |
| `web/` | 网页版（tv.cuven.us，Worker `cuven-tv`）：单文件 SPA `index.html`，加上光学配对的 `pair.js`、`pair-density.png` | 本文「网页版」「部署」 |
| `ios/` | 原生 iOS App「Cuven max」：SwiftUI + Metal，`CuvenLighting` 光影框架，UI 测试 | 本文「iOS App」；[设计规则](docs/ios-design.md)、[光影框架](docs/ios-lighting.md) |
| `windows/` | 原生 Windows App：WinUI 3，加上自研播放管线（WinHTTP → FFmpeg → D3D11VA → HLSL 色调映射 / 杜比视界 5 → WASAPI） | [windows/README.md](windows/README.md) |
| `live/` | 直播转播 Worker（live.cuven.us）：解开账户服务签的通行证，转 IPTV 的 HLS 直播、改写播放列表 | [live/README.md](live/README.md) |
| `audio-tx/` | 可选的转码 Worker：DTS / TrueHD / Opus / Vorbis / MP2 / MP3 / PCM → AC-3 5.1（精简 FFmpeg 编成 WASM） | 本文「可选：DTS / TrueHD 转码 Worker」 |
| `index/` | Cuven ᴿ 索引库 Worker（lb.cuven.us）：论坛 → TMDB → R2 索引，对照片库标出缺片，给请求添加推 PikPak | [index/README.md](index/README.md) |
| `request/` | 请求添加 Worker（tj.cuven.us）：五步流程、请求篮、智能凑批、App 接口、控制面板 | [request/README.md](request/README.md) |
| `transfer/` | 传输 Worker（transfer.cuven.us）：VPS 上 rclone 的面板，加上 `/api/link/*`（PikPak → Dropbox 批量传输、逐个文件核对） | [transfer/README.md](transfer/README.md) |
| `pairing/` | 光学配对（Cuven 粒子码 CPC）：规范、Python 参考实现、训练与模型；后端在 security.cuven.us | [pairing/README.md](pairing/README.md) |
| `vps/pass-pro/` | Cuven Pass Pro 加速节点：在 VPS 上一条命令装好 nginx 反向代理和分段缓存 | [vps/pass-pro/README.md](vps/pass-pro/README.md) |
| `watch/` | 「一起看」房间服务（watch.cuven.us，Worker `cuven-watch`）：每个房间一个 Durable Object，同步播放、等缓冲、聊天、邀请落地页；「Cuven Max Cloud」：保管、监控用户授权的外接服务器，影片可以分享（一起看或单独发链接），由它转给没有那台服务器的人 | [watch/README.md](watch/README.md) |
| `tools/tv-deploy/` | 把 `web/` 的三个文件打进一个小 Worker，发布到 tv.cuven.us | 本文「部署」 |
| `tools/typecheck/` | 在 Linux 上把 App 的片库、外接服务器、下载、云端同步那部分真的编一遍（苹果的框架用替身），半分钟；推送之前先过这个 | 本文「测试」 |
| `tests/` | Stream Worker 回归测试（`run.mjs`）、网页版测试（`web.mjs`、`web-play.mjs`、`web-pages.mjs`）、App 逻辑测试（`ios.mjs`、`watch-sim.mjs`）、App 外接影片库的测试（`external.mjs`、`emby.mjs`、`login.mjs`、`browse.mjs`、`webdav.mjs`、`remux*.mjs`）、性能基准（`bench.mjs`）、样片脚本 | 本文「测试」 |
| `docs/` | iOS 设计规则（每条带 HIG 出处编号）、光影框架设计、HIG 摘录（`docs/hig/`） | [docs/ios-design.md](docs/ios-design.md) |
| `.github/workflows/` | CI：`ios.yml`（IPA）、`windows.yml`（安装包），三个只在手动运行时截图的 iOS 工作流 | 本文「打包与 CI」 |

## 架构

**看片**：

```
Dropbox   /ram 电影 · /ram2 剧集 · /auto 刚传进来的（剧集在 /auto/ram2）
   │  临时链接 + Range；片库靠 Dropbox webhook 与定时任务增量刷新
   ▼
Stream Worker   stream.cuven.online（Stream_v25.js）
   · 片库清单、TMDB 与 Apple TV 元数据、剧集表（R2 快照 + 边缘缓存）
   · /stream 直链；/hls/… MKV → fMP4 HLS 现场重封装；字幕 → WebVTT；可选 audio-tx 转码
   · 签名只盖路径、不盖主机名：同一条地址在哪个入口都有效
   ▼
入口   直连 stream.cuven.online
       │ edge1 / edge2.cuven.online（Cloudflare for SaaS + 优选 IP，同一个 Worker）
       │ pass.cuven.us（VPS 上的 nginx，只转影片、分段缓存在磁盘）
   ▼
iOS「Cuven max」（自动优选入口）· 网页 tv.cuven.us（按 EDGE_HOSTS 实测）· Windows
```

**请求添加**（详见 [request/README.md](request/README.md)）：

```
App「请求添加」→ 请求篮（≤ 50，只存在手机上）→ 确认
   → tj.cuven.us 请求添加 Worker（D1 队列，每分钟一轮）
   → lb.cuven.us 索引库：按规格排好的版本 → 推进 PikPak 云下载（电影 /auto，剧集 /auto/ram2）
   → 下完清洗（电影取正片；剧集整理、核对整季、改名），名字加追踪码 [auto-m550-r13]
   → transfer.cuven.us → VPS 上的 rclone：智能凑批（最多 16 部一批）并行传进 Dropbox，逐个文件核对
   → Stream Worker POST /api/auto/sync：/auto 那一层马上收录 → App「立即播放」
   → 工作人员以后挪进 /ram、/ram2，追踪码跟着走，继续观看和片单不断
```

**登录与光学配对**（详见 [pairing/README.md](pairing/README.md)）：

```
要登录的设备（网页 / Windows / iOS 登录页）  security.cuven.us /v1/pair/*     已登录的 iPhone
  显示蓝色粒子云（码藏在粒子丝里）── open / wait ──▶      ◀── peek / approve ── 相机扫描 → 确认卡片 → 面容 ID
  拿到一套登录令牌，登进同一个账户 ◀───────────────────────┘
```

**Cuven 账户（security.cuven.us）**：登录名只用电子邮件；账户只从早期访问申请审批通过后开（App 里不能自己建）。密码经 TLS 交给后端，
后端加胡椒再 PBKDF2；登录拿到两张令牌（访问令牌 15 分钟、刷新令牌每用一次换新的）。想看、观看进度、播放设置、个人资料存在 R2，
跨设备同步。验证码、申请结果、登录提醒走 Cloudflare Email Service。后端的 Worker 和管理控制台（`/admin`）不在这个仓库里。

## 版本与部署现状

| 组件 | 仓库里的版本 | 跑在哪 |
| --- | --- | --- |
| Stream Worker `Stream_v25.js` | v25.50 | stream.cuven.online 上线的就是 v25.50（2026-12-24；Cloudflare 里的 Worker 名是 `muddy-math-2343`）；edge1 / edge2.cuven.online 经 Cloudflare for SaaS 路由到同一个 Worker |
| 网页版 `web/` | 没有单独的版本号，以 `main` 为准 | tv.cuven.us，Worker `cuven-tv`，用 `tools/tv-deploy/deploy.py` 发布 |
| iOS「Cuven max」`ios/` | 1.0（`MARKETING_VERSION`），构建号 = `ios.yml` 的运行号 | 未签名 IPA：`refs/ci/ios-ipa/<分支>`；`main` 上的构建另发 Release「ios-latest」 |
| Windows `windows/` | 1.0.0 | Release「windows-latest」；每次 CI 的包在 `refs/ci/windows/<分支>` |
| 索引库 `index/` | v7.10 | lb.cuven.us（Worker `morning-mode-3846`） |
| 请求添加 `request/` | 3.5.18 | tj.cuven.us（Worker `tj`，自带一个 D1） |
| 传输 `transfer/` | 936 | transfer.cuven.us（单文件；912 起可绑 KV `CFG` 让控制台改设置），加上 VPS 上的 rclone rcd |
| 转码 `audio-tx/` | FFmpeg 6.1.1 精简 WASM；2026-12-22 起大得离谱的请求不做 | Worker `cuven-audio-tx`（audio.cuven.us 或 Service Binding），可选 |
| 光学配对 `pairing/` | CPC 规范第 2 版 | 显示端 `web/pair.js`、iOS、Windows；后端 security.cuven.us `/v1/pair/*` |
| Pass Pro 节点 `vps/pass-pro/` | `install.sh` 1.0 | VPS，pass.cuven.us（灰云 A 记录） |
| 账户与同步 | v1 | security.cuven.us（不在本仓库）；旧的 check.cuven.us 已下线（只摘了域名） |
| 一起看 `watch/` | v4（迁移标签 v4：房间 + 收件箱 + 「Cuven Max Cloud」的保管处 + 快速添加的影片列表） | 上线的就是 v4（2026-12-23）。watch.cuven.us，Worker `cuven-watch`（2026-12-18 上线，同日加 @ 邀请），用 `watch/deploy.py` 发布；@ 邀请要账户服务的用户名和 `/v1/watch/invite`（同日上线） |

## iOS App「Cuven max」（`ios/`）

100% 原生：SwiftUI 界面 + Metal 效果 + 系统播放器（AVPlayerViewController），不嵌网页。直接调 Stream Worker 的接口，
用 Cuven 账户登录（和网页版同一个账户）。最低 iOS 26（Liquid Glass），用 Xcode 27.1 或更新（iOS 27.1 SDK）编译：iPhone Duo 的侧边一列和半折
要这一版 SDK。适配 iPhone、iPhone Duo（折起、展开、半折）和 iPad（普通、iPad Pro 11 / 13 寸）。界面规则见
[docs/ios-design.md](docs/ios-design.md)，每条都标了 Apple HIG 的出处编号。

| 部分 | 做法 |
| --- | --- |
| 导航 | 五格：主页 / 探索 / 请求 / 搜索 / 我的（头像）。**iPhone Duo 折起**（横竖都算）和**展开横拿**时，收起系统标签栏，侧边那一列里换成一枚深色竖向 Liquid Glass 胶囊（`DuoNav.swift`，照 Netflix），选中那一格垫一块亮一点的胶囊、滑过去；边缘折射、反射旁边画面的颜色。**别的 iPhone**（含 Duo 展开竖拿）：底部正中横着同一枚胶囊，同样带光线反射。**iPad**：系统标签栏 / 可变侧边栏。再点当前那一格回到这一格的根页面；接了键盘时 ⌘1–5 切页、⌘F 搜索 |
| 登录 | 登录首页：品牌蓝底上的「Cuven max」收成 App 图标，「ideas in motion.」，三列海报从上往下流；两颗胶囊「使用光学 ID 登录」「使用账户密码登录」，标题和胶囊之间一行「还没有账户？申请早期访问 →」（申请页 `EarlyAccess.swift`，Apple 蓝底的句子表单；交上去以后的寄信转场原样跑原版 HTML 的 three.js 场景：`EarlyAccessFilm.swift` + `Resources/FolderFilm/`；交到 security.cuven.us，控制台批准以后开账户、发邮件）。账号密码流程（后端 security.cuven.us）：电子邮件、密码、忘记密码（邮箱验证码 → 设定新密码）、不改密码用验证码登录、面容 ID 快速登录（开着的话退出登录时登录「停」进受面容 ID 保护的钥匙串，解锁就回来）；App 里不能自己新建账户（用户要求「不允许主动创建账户」：查不到只说「未找到此账户」，没有资格的回首页申请早期预览访问）。登录页主按钮下面一行「使用触控 ID 登录 / 光学 ID 登录」（面容 ID 的机型写面容 ID；光学 ID 登录就是以前的「用 iPhone 扫描登录」），再下面「忘记密码？」；90 天没用过自动登出，在别的设备上被登出、改了密码、账户停用时回到登录页并说明原因。想看、观看进度、播放设置、头像和资料存在云端（R2），换设备登录就在。每次登录成功先撕膜：Apple 白灰的卡片（黑字，Cuven Max 用 Apple 蓝）盖在糊着的主页上，底边拉条往上揭、或点叉自动揭掉（`WelcomePeel.swift`，取代原来的欢迎页；已登录的人更新后第一次打开也出一次），然后是「数据与隐私」同意（和网页版同一个键 `cuven_privacy_consent_v1`，政策版本一换就重新问） |
| 光学配对 | 主页「主页」大字右边一颗光学扫描钮：扫另一台设备上的粒子云，看确认卡片（哪台设备、在哪里），面容 ID 批准，那台设备就登进同一个账户（扫描端凭自己的登录批准；那台设备不在同一个国家或地区时要点两下确认） |
| 片库与图 | `/api/all` 取片库清单，`/api/tmdb-batch` 一次 80 个文件名取元数据。同一部片（同一个 TMDB 编号）有几个文件时，只显示规格最高的那个，详情页列出全部版本。电影的图先用 Apple TV 官方素材（`POST /api/atv/art`），TMDB 兜底。片库、元数据、图都存在本机：打开先显示上次的，网络回来再换新。字标在 HDR 屏上走 HDR（白字最多 2 倍 SDR 白） |
| 主页 | 照 Apple TV：铺满的轮播头图（`/api/atv/hero`，Apple TV 无字背景 + 官方字标，7 秒翻一页）→ 继续观看（液态玻璃进度气泡）→ 精选电影（3:4 大竖卡）→ 今年 → 探索片段合集（9:16 竖卡，点开像刷短视频一样看预告片）→ 去年 → 编辑推荐（每天一部，预告片在 Wi‑Fi 下用系统后台下载存到本机，`TrailerCache`）→ 精选剧集（立体海报叠成一扇）→ 动画片区、动作片区、喜剧片区、严苛品质区 → 结尾两排反向慢走的字标卡和「查看全部影片 ›」。卡上只有画面（无字主视觉 + 官方字标），全 App 不写影片计数 |
| 探索 / 搜索 / 全部影片 | **探索**：只放有预告片的电影，按评分加权随机，一部一章，画幅先铺满整屏再收回 16:9，预告片静音、从第 10 秒起做背景；再点一下「探索」换一轮。**搜索**：中文名、英文名、原名、年份都能搜；「全部 / 电影 / 剧集」三类；结果下面是「可请求添加」。**全部影片**：今年一直到 2020 年，一年一节（跨了年是顶上多一节，底下不少：`FilmYears.swift`），分「可立即播放 / 可申请」（请求添加的 `/app/years`，一次问最近八年），「可立即播放」最后一节「更早」是 2020 年以前的，每节的「电影 ›」「剧集 ›」进分类页。**合集页**照 Apple「游戏」App 的合集页 |
| 详情 | 电影和剧集同一页（`WebDetail.swift`）：头部是 Apple TV 素材，底部渐进式模糊化进画面主色；往下滑时大字标散成粒子、在顶上那条里重新拼成小字标（`LogoParticleField.swift` + Metal）。往下依次是简介、分集（剧照下段渐进式模糊）、预告片与剧照、演员（推进个人页）、影片详细信息（上映、时长、流量能效、推荐等级）、更多同类。**下载**：别的 iPhone 和 iPad 在导航栏右上；iPhone Duo 侧边一列时，「播放」那一行有一颗「+」，点开形变成一条选择滑块（返回 / 下载 / 从头播放 / 收起），拖或点都能选（`DetailArcMenu.swift`）。「分享」已移除，别人发来的 `cuven://movie/<TMDB 编号>` 照样能打开同一部的详情页 |
| 播放 | 点「播放」系统全屏播放器立刻弹出，首帧之前盖着和网页版一样的加载画面（极光 `Aurora.metal`、进度按真实阶段走）。片源：`/api/stream-sign` 给了 HLS（MKV）就先看 `info.json`，否则走 `/stream` 直链。每一集开始时按「首选音轨 / 首选字幕」选好；续播（看过 30 秒以上、没到 95%），每 5 秒存一次进度，剧集播完接下一集。正片除了 Duo 展开都横屏。音轨、字幕菜单、画中画、AirPlay、杜比视界都是系统的 |
| 半折 | iPhone Duo 半折时（iOS 27.1 的 `reservedRegions(kind: .division)`）：折痕横着是桌面形态，上面画面、下面控制面板；折痕竖着是书本形态，一页画面、一页控制。控制面板是液态玻璃的 Touch Bar + 卡片区，玻璃底下那一层光由 `CuvenLighting` 框架（Swift 6 + Metal）按画面实时绘制（[docs/ios-lighting.md](docs/ios-lighting.md)），光效模式（标准 / 影院 / 沉浸）在 Touch Bar 的「光效」里换。摊平、合上照旧是系统播放器 |
| 视差观影 | 系统播放器顶上那排控件里、画中画 / 隔空播放右边的立方体玻璃钮（实验；短剧不接；跟着系统控件一起显示、淡出）。每次播放（打开播放器、换下一集、从头再放）时按钮下面挂一个玻璃气泡「Cuven Max的全新舒适光学观影已推出！我们为您喜爱的影片添加了纵深感。」：尖指着按钮、往右展开，跟着系统控件显示 / 淡出，加载画面还在时不出；点气泡、点立方体按钮或这一次一共露出满 8 秒只收起这一次，点气泡里的「不再提醒」以后都不出（记在本机，`UI/Player/ParallaxTip.swift`）。名字叫 **Cuven Optical Immersion**，效果是**舒适光学系统**：屏幕当一扇窗，整幅画面在玻璃后面跟着头挪（按两眼的位置和眼睛离屏幕的远近：离得越近错开得越多，四边的窗框内侧跟着头露出来），控件、字幕浮在玻璃前面反着挪，影子落在画面上、头一动跟着画面错开；四边向内渐进的模糊，叫出控件时顶栏、底栏后面也各有一条；可以「全屏」（舒适光学会将画面铺满屏幕以提供沉浸效果）。分隔线式假 3D（Cuven Optics Lite）和按深度模型分层的「深度分层」都按用户要求拿掉了（以前下载到本机的深度模型会顺手删掉）。让 3D 感更强的几样（设置里各有开关，默认开）：**画面破框**——系统的人像分割（`Core/ParallaxMatte.swift`：为视频调的 balanced、序列处理器前后帧连着看；每一帧取正在显示的那一帧，不插值、不借别的帧；缩成小图按时间平滑、边很软；切镜头、拖进度条时重来；iPad Pro（M 系列芯片的 iPad）抠图更精细；发热、低电量时降频）抠出人，人走到画面边上时窗框的暗边、边上的模糊、玻璃反光在人那里让开，人像伸出了窗外；破框的强弱慢慢淡入淡出、有迟滞，大特写、人太小、刚切镜头时整体淡掉；**单眼模式**——闭上一只眼，视点换到睁着的那只眼（两只眼各自的位置和睁闭都量，0.12 秒滑过去）；**玻璃反光**——画面边上那一圈「玻璃」按房间里主光源的方向反光（ARKit 从脸上的明暗估，没有就按重力当成头顶的灯），头一动、设备一转亮点跟着走，房间暗就淡；**跟着视线对焦**——校准过视线、正盯着画面里一处时，看人时背景微微虚、看背景时人微微虚；**轻微浮动**——头和手都不动 2 秒后视点慢慢转一个小圈，一动就淡掉。头部和眼睛追踪（`Core/HeadTracker.swift`，画面不存不传）：ARKit 面部追踪为主（`Core/HeadARSource.swift`；有原深感的机型——iPhone、iPad Pro——用红外点阵量深度，毫米级的距离、暗处照样追；没有的用前置摄像头 + 系统的神经网络估 3D 人脸；两眼的 3D 位置由 ARKit 按界面方向摆正成屏幕坐标、按米算，摄像头装在哪条边（iPad Pro 2024 以后在横边上）、离屏幕中心多远都不影响，上下左右同一把尺子），开不起来或 5 秒认不到脸（iPhone Duo 换屏以后）换成前置摄像头 + Vision 关键点（眼角定位，眨眼、表情不跳；按平均瞳距和焦距估距离；上下也按画面宽量）；iPad 的「人物居中」追踪时关掉；分屏、台前调度、通话时摄像头被系统收回，画面回正中、提示一句，还回来接着追；设备很热（系统的 serious，摸着不一定烫）时降到 30 帧接着追、什么也不说，过热（critical）才停摄像头、只说一句，凉下来 20 秒后自己恢复；转头时两眼距离按角度补回来；先把手机自己转的那部分（陀螺仪 × 眼睛离屏幕的距离）去掉再滤波，上屏时按那一帧拍下的时刻推；认错的一帧丢掉；没有手动校准，头稳着时正中慢慢跟着新坐姿走；追踪越稳死区越小（原深感 2.4 毫米）。设置里「校准视线（7 点）」（`UI/Player/GazeCalibrationView.swift`，按追踪方式、摄像头、界面方向各存一份；追踪停着时写明为什么，不干等），校准完有视线测试。强度弱 / 中 / 强 / 沉浸（默认沉浸）。HDR、杜比视界照原样（同一时间只有一层画面接着播放器）。**iPhone Duo**：用系统的虚拟前置摄像头（合上 / 翻开自己换内外屏那一颗，一换就重新校准），画面方向按 `RotationCoordinator` 给的角度，再按人脸是否横着 / 倒着自动纠正；内屏摄像头开着时多出的保留区、外屏角上的摄像头，控件按 `reservedRegions(kind: .occlusion)` 让开。设置里有强度、轻微浮动、画面破框、单眼模式、玻璃反光、全屏、校准视线、跟着视线对焦（开始追踪、转屏、iPhone Duo 换摄像头时自己校准，没有手动的重新校准和左右 / 上下反向） |
| 流畅插帧 | 账户与设置 › 播放 › 流畅插帧：关闭 / 自研引擎（GPU 估运动、按屏幕刷新率现画，到 4K）/ 仅系统插帧（1080p 及以下）。HDR10 / HLG 插帧是实验项，杜比视界始终原样播放。插帧那一层约 0.35 秒没有新画面就藏起来、露出下面的系统画面，不会停在一帧上 |
| 自动恢复 | 见下面「播放稳定性」 |
| 预先缓存与下载 | 网不好、或「网络速度」低于 50% 时，电影详情页的「播放」换成「预先画面质量处理」：从续播的位置往后把 HLS 分段下到本机（最多文件大小的一半，留出 max(5 GB, 总容量 10%) 的空间，最多 3 部），用系统后台下载，到 25% 发一条本机通知。「立即播放」走本机代理 `http://127.0.0.1:<端口>/c/<编号>/…`（`PrecacheServer.swift`）：有的分段从本机出，没有的边取边存。「下载」是同一套做到 100%，离线也能放，不会被挤掉。一按「下载」，屏幕顶上滑下来一枚玻璃胶囊（`DownloadPill.swift`）：海报、字标、一圈进度带暂停；别的页面上几秒后收成一小颗，点它展开，往上一划收走 |
| 改进兼容性 | 账户与设置 › 兼容性：关闭 / 标准 / 增强，给 A13 及更早的芯片、iPad（第 9 代）这类机型。**标准**：经本机代理改 HLS 主列表和初始化分段里的规格标记（HEVC 标到 Main · Level ≤ 5.1、杜比视界 5 档 Level ≤ 7、去掉 SUPPLEMENTAL-CODECS），字节数不变、画面数据一个不动。**增强**：再去掉 VIDEO-RANGE / HDCP-LEVEL，分辨率、码率、帧率封顶，杜比视界 8 档按 HDR10 基础层放（修 AVFoundation -11868）。默认按机型（GPU 不到 Apple 7 代或内存不到 3.5 GB 就是标准）。起播失败时一档档往上试，再试同一部规格更低的版本。上限可以由「获取软件更新」热更新 |
| Cuven Pass Pro | 全自动，没有开关。候选入口：直连、`/api/edge` 列出的 Cloudflare 入口（`EDGE_HOSTS`，现在是 edge1 / edge2.cuven.online）、运行时配置下发的 `pass.edges` 和加速节点 `pass.nodes`（默认 pass.cuven.us）。先同时 ping（`/api/edge/ping?b=0`，3 秒不回的不要），再在延迟最低的三个里各下一段比速度（差不到 8% 时延迟低的胜）；结果按网络类型记 6 小时，换网络或过期在后台重选。播放前确认入口能用，播放中入口出错就 10 分钟内不用它，马上换次优的。只有影片走选中的入口，接口照旧直连；只认 cuven.us / cuven.online 下的主机名（`PassPro.swift`） |
| 获取软件更新 | 账户与设置的「网络」「兼容性」两组各一行：取 `/api/app/runtime`（Stream v25.7），拿到就生效、存在本机。内容是加速节点表、额外的边缘入口和改进兼容性的上限；下发 `pass.nodes: []` 就是远程撤下加速节点。账户页打开时，离上次取超过一天会悄悄取一次（`RuntimeUpdate.swift`） |
| Cuven Smart Library | 「我的」› 观看 › Cuven Smart Library（以前叫「我的服务器」）：加上自己的 WebDAV、Emby、Jellyfin，上面的影片和剧集并进片库，和自己的片子一样找、一样看；看到哪儿和服务器互通，没有这台服务器的朋友也能一起看。见下面「Cuven Smart Library（外接影片库）」 |
| 请求添加 | 片库里没有的影片（影片库索引里的全部电影、剧集），详情页「播放」换成「上滑申请添加」胶囊，放进请求篮（最多 50 部电影或剧集的一季，按「确认」一次提交）。标签栏「请求」是请求中心：五步进度卡（等待制片商 → 等待回应 → 等待品质管理 → 等待传输 → 最终发行审批）、凑批进度、最近 10 个请求。有进行中的请求时每 30 秒问一次 tj，没有时 5 分钟一次（带 ETag，失败按倍数放慢，最慢 10 分钟）；问自己的请求、提交时除了账户编号（`x-cuven-user`）再带登录的访问令牌（`Authorization`，只给 tj.cuven.us），服务器凭它核对是本人；就绪、没能添加、暂时没有片源时发本机通知，App 不在前台时靠系统偶尔叫醒看一眼（有在跑的最早 15 分钟后，等片源的最早 4 小时后，准不准时由系统定；重签工具改了包名、没把后台任务的名字跟着改的，系统可能一直不叫醒，那就等打开 App 时再说） |
| 账户与设置（「我的」） | 照 Apple「游戏」App 的个人页：头像主色的渐变底、头像和名字、个人资料卡，然后是：**网络**（网络速度滑块 + 自动调整、获取软件更新）· **使用洞察**（本机真实流量，正片和预告片的流量每 5 分钟报给账户服务，供风控按 24 小时算——从「Cuven Smart Library」放的只记在本机，不报；「清除缓存」打开整屏的 Prismatic Data Dissolution 动画，Metal）· **观看**（Cuven Smart Library〔第一项，用户要求 2026-12-24〕、继续观看、想看、清除继续观看；新片上架通知：片库多了没见过的电影、新的一季剧集，就合成一条本机通知，App 打开时和系统在后台叫醒时看，不重复，`NewTitles.swift`）· **播放**（自动播放下一集、流畅插帧、**播放器诊断**、首选音轨、首选字幕、智能字幕状态）· **兼容性**（改进兼容性、获取软件更新）· **登录与安全**（面容 ID、登录方式与时间）· 退出登录 |
| 小组件 | 主屏幕小组件「继续观看」（扩展 `CuvenWidgets/`，画面和数据在 `Shared/`），照 Apple TV 的继续观看小组件：小号 1 部、中号 2 部、大号顶上一张大画面加几行（越高行数越多；大画面左下是这部片的海报 logo，没有 logo 的用片名），iPad 还有特大；右上角字标「Cuven Today」（Playfair Display Black 900 Italic，`ios/Shared/Fonts/`，OFL），配色跟随系统浅色 / 深色。没看完的电影和剧集按最近看的排，一部都没有就换成最新加入的（电影、剧集，用户自己服务器上的一起算）；点一部打开它的详情页（`cuven://movie/…`、`cuven://series/…`）。App 把名字、灰字、链接和缩好的图写进 App Group（`group.us.cuven.tv`；重签改过名的自动认：可执行文件里签进去的权限 → `embedded.mobileprovision` → `ALTAppGroups` → 按新包名推的，拿得到的每个都写一份），小组件只读、不联网（`Core/WidgetExport.swift`）。「我的」›「观看」›「小组件」推进小组件页（这一页收起自己画的导航）：上方亮色预览，底部「小 / 中 / 大」滑块，换尺寸时预览无缝形变（几种尺寸是同一套图、片名、字标、细线，位置、大小、字号、颜色连续地变过去：`Shared/WidgetViews.swift` 的 `WidgetArrangement`；`UI/WidgetPreview.swift`，右上角「+」说明怎么加到主屏幕） |
| 报告问题 | 在任何页面晃一下手机（「我的」›「反馈」里能关），先截下当前整个窗口，再从最上面那一层弹出「报告问题」（UI 照 ChatGPT 那张：截图能去掉、写描述、晃动开关、提交；`UI/FeedbackSheet.swift`）。提交时连同一份诊断 JSON（App 版本、设备、窗口和 Duo 形态、网络、登录和当前标签页、几项设置、App Group 和小组件、最近 800 行 `Perf.log`、播放器事件；`Core/Feedback.swift`）上传到 `https://feedback.cuven.us/report`，一整包 JSON，截图是里面的 base64（不用表单：防火墙会把表单里的图片和日志当成攻击，回 403）：Cloudflare（Cuven Team）上的 Worker `cuven-feedback`，存进 R2 桶 `cuven-feedback`（`reports/<日期>/<时分秒-编号>/` 下 report.json、screenshot.jpg、summary.txt；Worker 源码不在本仓库）。「我的」›「反馈」›「报告问题」不晃也能打开。上传不了时（服务器拦着、没网）点「改用分享发送」，用系统的分享把报告 JSON 和截图发出去；报告里另有 perf 一节：主线程卡顿记录（`Core/StallWatch.swift`，Release 包里也开：主线程连着忙 34 / 100 / 250 / 1000 毫秒以上各几次、最长多久、最近 20 次 100 毫秒以上的在哪一页）和侧边胶囊取色一次的耗时 |
| iPad | 按窗口宽度分档（`DSMetrics.Tier`），网格、卡宽、头图高度跟着档走；宽窗口里请求中心左右两栏、详情页「简介」和「影片详细信息」并排；触控板指针悬停、ProMotion 120 帧、HDR 字标。多窗口没开：全 App 只有一个播放器 |
| iPhone Duo | 按 Apple 的 [Designing for iPhone Duo](https://developer.apple.com/design/human-interface-guidelines/designing-for-iphone-duo)：内容只按安全区和尺寸类别排版，不认机型；所有页面全屏，横排一直铺到侧边那一列底下，字和按钮留在安全区里。展开以后是 tvOS 的样子：同一套部件按可用宽度长大。用 Xcode 26 编的包在 Duo 上只能待在状态栏那一列左边，所以 IPA 在 Xcode 27 上打 |
| 界面语言 | 「我的」›「语言」：跟随系统 / 简体中文 / English，选了马上换、不用重启，停在哪一页还在哪一页；登录首页右上角也能换。英文界面里片名优先用英文名，类型、季、日期、时长都是英文写法，简介、演职员、分集名、人物页也是英文的（片库 v25.25 起）；小组件跟着 App 里选的语言。系统自己的界面（播放器的音轨 / 字幕菜单、系统弹窗的按钮）下次打开 App 时跟上。做法见下面「界面语言」 |

### Cuven Smart Library（外接影片库，`ios/Cuven/External/`）

用户要求（2026-12-22）：「允许用户在设置中添加 webdav/emby/jellyfin/ 以扩展影片库」。App 直接连用户自己的服务器，不经过片库服务，也不经过加速线路；
没同意「Cuven Max Cloud」（见下面）时，服务器的地址、文件夹、文件名一概不发出去，要 Cuven 的服务帮忙的只有这几件：认片（发整理过的片名、年份或 TMDB 编号）、找在线字幕（见下面「字幕」）；认出了是哪一部的，再问 Apple TV 上的画面（TMDB 编号和 TMDB 上的片名、年份）、这部剧还能请求哪几季（只发 TMDB 编号）。

- **加一台**（`UI/ExternalServersView.swift`、`ExternalConnect.swift`）：填地址（没写协议、端口的自己试）→ 登录（WebDAV 是 Basic / Digest）→
  挑媒体库或文件夹（不挑 = 全部）。服务器证书是自签的，把指纹给人看过、点了信任才连；换了证书会再问。登录被拒的（密码不对、不让这台设备登录、被防火墙拦下）分开说，密码不对的不反复去试。加好、头一次打开它的页面时问一次有没有 Cuvee 协议的入口（`/cuvee/ws`，不登录），有就弹一张说明（`UI/ServerNotice.swift`）；没有的过三十天再问。
- **使用代码登录**（`EmbyClient+Code.swift`、`ExternalCode.swift`、`ExternalStore+Code.swift`、`UI/ServerCodeStep.swift`）：Jellyfin 开了「快速连接」的，登录那一步能不输密码：App 出六位数字，在已经登录的 Jellyfin 里批准。每 5 秒问一次，只在那一页开着时问；过了期换新的，连着三个没人批准就停下。
  这样登录的没有存着的密码（钥匙串里 password 是 nil）：令牌作废了先问一句确定，再等人重新登录；只改地址时带着令牌走；换设备从云端恢复的等人登录；分享时给云端的那一次，由手上这个登录去批准。钥匙串这会儿读不出来的什么都不写，免得把存着的密码盖掉。
- **Plex**（`Plex*.swift`、`ExternalStore+Plex.swift`、`UI/PlexSignIn.swift`）：第四种服务器。不填地址、不在 App 里输密码：打开 Plex 自己的登录页，登录好了列出这个账户能看的服务器，挑哪几台收哪几台。
  App 别处不用知道它的接口不一样：`EmbyClient` 照旧问它那几样，去 Plex 的出口（`ExternalHTTP.plex`）换成 Plex 的问法，回来的再换成 Emby 的写法（`PlexBridge.swift`、`PlexWire.swift`）。接口照官方说明（developer.plex.tv/pms）；说明里没有的有三条：从「继续观看」移除、账户退出，还有老服务器列「继续观看」用的 `/library/onDeck`。
  - **线路**由账户给：家里的、外网的、Plex 中转的。刚打开、换了网络时挑最靠前又通的；人在「线路」里挑了哪条，换网络以前就用哪条。都不通了拿账户的令牌再要一次现在的地址。明文只在自己家的内网里走。
  - **令牌**：每台服务器有自己的，账户的那一个只发给 plex.tv，都在钥匙串里。服务器的不认了再要一次，给的还是同一个就歇一刻钟；账户的也不认了才请人重新登录；最后一台移除时让账户的作废。取图也要带令牌，由出口加上，不进存着的地址和缓存。
  - **怎么放**（`PlexPlay.swift`）：先问服务器让不让，再取原文件，照样在本机换封装；它只肯转码的放它转出来的。不在家时，服务器的主人和看的人都没有 Plex 订阅的，Plex 不给影片：直说，不绕、不反复试。服务器的主人停掉播放时停下来，把他写的那句话给人看。
  - **没有的**：收藏、连载中、下载、合集。不进 Cuven Max Cloud（不存、不看在不在线、不记遥测、没有快速添加），也不能分享、一起看：Plex 的使用条款不许替别人用它。
- **「文件」里的文件夹**（`ExternalFolder.swift`、`ExternalFolderGate.swift`、`ExternalStore+Folder.swift`、`UI/FolderPicking.swift`）：移动硬盘、「文件」里连着的 SMB 共享、我的 iPhone、iCloud 云盘，挑一个文件夹就是一处片库。开的是系统的选取器，没有地址、没有登录。
  收清单、认名字和 WebDAV 是同一套（`WebDAVClient` 把「这里面有什么」改成问 `FolderDisk`），读影片走的还是外接影片那条路（`ExternalHTTP.disk`）。一次只列一个文件夹；隐藏的、系统的、包、链接都不收。打开 App、回到前台时隔一刻钟重收一次（又大又慢的隔得更久），下拉时隔一分钟。
  - **在哪儿**只有书签知道，书签在钥匙串里，不出这台设备；名单里存的是一串搅过的编号和加进来时的名字；它和 Plex 另存一份，退回不认得这两种的老版本时别的几台还在。「重新选取文件夹」以后影片的编号不变，看到哪儿了都在。
  - **硬盘拔了、共享断了**：名单写「未连接」，影片留着，放的时候直说；插回去接着用。共享卡死的，列文件夹最多等 60 秒、读一次最多等 25 秒，不耽误别的。
  - **内容还在网上的**（iCloud 云盘、别家的网盘）：照样列着，不碰它；点了播放才请系统下到这台设备，加载画面上说一声，下完自己放。
  - **没有的**：下载、线路、分享、一起看；不进 Cuven Max Cloud。没写编号的影片，和 WebDAV 一样只把整理过的片名和年份拿去认。
- **几条线路**（`ExternalStore+Lines.swift`、`ExternalStore+Net.swift`、`UI/ExternalLinesView.swift`）：同一台 Emby / Jellyfin 可以存几个地址（内网、外网、反代）。平时只用一条，它不通了才按先后换到编号对得上的。
  换了网络、回到前台、下拉时，手上的不是这个网络上最该用的（在家是内网那条，在外面是记着的、量过最快的），就问那条一声，通了换回去：一次只问一条，同一个网络五分钟里不再问，正放着片不换。
  「登录信息」›「线路」里自己挑的先不动，它不通了或者换了网络才不算。放着放着老是卡（两分钟三次）的，每条线路各读 1 MB，有快两倍以上的就从这一秒换过去。哪个网络用哪条只记在这台设备上。
  同意了「Cuven Max Cloud」的，云端查到主要的那条不通时，会按先后问问存着的别的公网地址（不带令牌，最多三条），App 换线路时先试它说还通的那条。一台设备上加了、删了线路，别的设备跟着改；正用着哪一条是各台自己的。
- **存在哪**：密码、令牌在钥匙串里（只在这台设备上）；服务器的地址、名字按 Cuven 账户记在本机，退出登录就不显示了。同意「Cuven Max Cloud」以后才另存一份到云端。都不写进诊断日志；这几页开着时「报告问题」不带截图。
- **取清单**：WebDAV 没有搜索、也没有「最新加入」，整个读一遍（6 小时一次）。Emby / Jellyfin 不整库读（用户要求 2026-12-23「不要扫库应该用高效的办法对这种大型 emby 库」）：
  每台只取最新的一小批和用过的那几部（`ExternalKept.swift`），翻到哪一页取哪一页，点开哪一部才取全它（`ExternalBrowse.swift`、`UI/ServerViews.swift`）。文件多大服务器没写的（没放过的 `.strm`），打开详情页时向它要头一个字节问出来（`ExternalStore+Size.swift`），「流量能效」用。登录失效了就停下，等人重新登录。
- **翻库**（`UI/ServerViews.swift`、`EmbyClient+Library.swift`）：电影、剧集、家庭视频、音乐视频、合集都能翻；能按没看过、收藏、4K、连载中、类型、年份筛。排序有最新加入、上映日期、评分、片名、最近观看、片长（服务器不认的不列），又点一下正用着的就反过来；「随机」照着筛的条件打开一部。
  怎么排、只看哪些一个库一份，只记在这台设备上（`ExternalStore+Memory.swift`）。家庭视频、音乐视频不进影片库，也不拿名字去认。
- **服务器的页面**（`EmbyClient+Lists.swift`）：先后是继续观看（手上现成的，不另外问）、收藏、各个媒体库、「因为你看过《…》」、播放列表。推荐是服务器自己算的，滚到了才问，一天最多一次，存在本机；看过的不推，凑不满三部的不出。
  播放列表照它自己的先后，夹着的一集集换成那部剧，歌单不列。用户在 Emby 主页上自己加过、改过名、换过先后的，照他排的来，没列到的库接在后面；没动过的、在 App 里挑过库的，照原来的样子。仿 Emby 的服务只有前三样。
- **并进片库**（`ExternalShelf.swift`、`ExternalStore.swift`、`AppModel`）：路径写成 `ext:<服务器>/<编号>`。片库里有的（同一个 TMDB 编号；没编号的看同名同年）卡片不变，外接的那份进详情页的版本列表；没有的多一张卡。
  剧集一季一季并，同一季外接的那份集数更多才用它，几处来源在季菜单里能换。第 0 季是特别篇，排最后。点开一部时顺便问别的服务器有没有同一部；点开的条目一集都没有（同一部剧在服务器上有两个条目、其中一个是空的），就换到有集的那个；
  榜单那样拼出来的库，列表上有、按编号问却没有：在整台服务器上按编号、片名找真的那一部，电影、剧都换过去。都没有的说服务器上还没有。
- **搜索**（`Core/LibrarySearch.swift`、`TitleIndex`）：片库、几台服务器、能请求添加的一次问遍，同一部只列一条，服务器上的先到先列。
- **认片**：Emby / Jellyfin 用服务器自己写的 TMDB 编号，没编号的就用服务器自己的资料；WebDAV 从文件夹和文件名里认（`ExternalNaming.swift`），
  只把整理过的片名和年份拿去问片库服务，不带服务器地址、文件夹和原文件名，认不出的两周后再问。
  Emby / Jellyfin 上没编号的，同意了「Cuven Max Cloud」也这样问，但**只补封面和字标**（用户要求 2026-12-23「如果emby不提供改用Cuven Max Cloud提供」「Cuven Max Cloud仅补封面和海报logo」；`ExternalShelf.art`）：
  片名、简介还是服务器自己的，也不当成认出来了。字标先问露出来的那几张卡，没问成的过一会儿再问；翻到过的留着，下次直接有。
- **怎么放**（`ExternalPlayback.swift`）：本机代理多一条 `/e/<令牌>/…`，边从用户的服务器读边换成系统播放器认得的样子：
  | 文件 | 做法 |
  | --- | --- |
  | MKV | 在本机换封装成 fMP4 的 HLS（`Remux/`，和 Worker 的重封装同一套算法移植过来）：杜比视界、HDR10+、章节、字幕（SRT / ASS / PGS / 旁边的字幕文件）照旧 |
  | MP4 / MOV | 原样转，只改文件头里播放器会拒播的几个标记；旁边的字幕文件做成文字轨接在后面（`RemuxMP4*.swift`） |
  | DTS / TrueHD / Opus / Vorbis / MP2 / MP3 / PCM 音轨 | 在本机转成 AC-3 5.1（`RemuxAudio.swift` + `Vendor/CuvenTx`，和 `audio-tx/` 同一份 C 代码） |
  | TS / M2TS / FLV 里的 H.264、HEVC | 在本机换封装，画面原样拷，和 MKV 一样是 fMP4 的 HLS（`Engine/` + `Vendor/CuvenVx`）。没有索引，时间按位置推（`EngineClock.swift`） |
  | AVI / WMV / RMVB / VOB / 3GP，和 VC-1、MPEG-2、10 位 H.264 的画面 | 在本机解码（隔行的顺手去掉），再用手机的硬件编码器编一遍；转码库不认的声音（WMA、Cook……）先解成 PCM |
  | 光盘镜像（ISO） | 用户要求 2026-12-23（真机截图「此设备不支持这部影片的格式」）。不整张取、不解密：读盘里的目录（UDF 1.02 / 2.50，`ExternalDiscVolume.swift`），蓝光照播放列表找正片是镜像里的哪几截（菜单循环、假列表不算；有几部、几集的照服务器说的片长挑），DVD 放最大的那一套，接起来当一份 TS / VOB 交给引擎（`ExternalDisc.swift`）。时间、语言、章节、拖动用的索引都用盘里现成的；认出来的位置存在本机。里面只放着一个 MKV、MP4 的，放那一个 |
  | 本机放不了的（没有 AV1 解码器的机型、解不动的……） | Emby / Jellyfin 请那台服务器转码，经本机代理转给播放器（`ExternalRelay.swift`），音轨照样在系统菜单里换；WebDAV 说一声放不了 |
  | `.strm` 指到 m3u8 的 | 照那份列表放，经本机代理转，不带服务器的令牌 |
- **开得快**（`ExternalPlayback.ready`、`ExternalReel.url(_:from:)`、`ExternalNotes`）：在详情页上停一秒，「播放」要放的那一份就先打开好（问地址、读文件头、建索引、找字幕），点下去直接开播；停在主页上时先备好「继续观看」的头一部。
  一次只留一份，换一部、离开就停。按流量计费、低数据模式、正在放着、服务器还没探过的（没放过的 `.strm`：一问播放信息它就要去探整个文件）、刚说过太忙的都不做，也不算进运行情况的统计。
  接着看的，本机的主列表写上起点（`EXT-X-START`），直接从断点那一段读起。放过的 MKV、MP4 大小没变就不再重读文件头（MP4 的长片文件头有好几 MB：看过一遍就留着，播放器自己来要时从手上给，`Remux/RemuxHead.swift`）；关了播放器两分钟内再点开，接着用刚才那一份（这会儿里换过网络、换过线路的重开）。片库自己的影片也一样：详情页上先问好签名、入口、资料，断点由 Stream v25.50 写进主列表。
- **网速撑不住原画**（`ExternalEase.swift`）：两分钟里卡了三回，或者一直等着、量到的网速不够它放的，按这个次序来，都从这一秒接着放：
  - **换线路**：有明显更快的地址就换（见上面「线路」）。
  - **换一份**：别处有同一部、放得动的（`ExternalStore+Twin.lighter`）。知道多大、平均下来在这个网速七成半以内的才算，规格高的在前；片库里的不走那台服务器的上行，只要不比现在这一份大也算。一起看着的、分成几段的不换。
  - **请服务器压小**：Emby、Jellyfin、Plex 允许转码的，请它压到这个网速七成半以内最高的一档（1–20 Mbps）。答应了才换过去，不肯就接着放原来的，往后也不一打开就问。一部最多两回；两小时里在同一个网络、同一条线路上再放别的大片子，一打开就是压过的；换了网络照原画放。
  - HDR、杜比视界的先看一眼（`ExternalShade.swift`）：压成普通画面要换算颜色，服务器主人开着这一项才换，问又问不出来。取它真给的头一点画面，参数集里明写着普通颜色的才换过去；
    还标着 PQ、HLG 的，没标的，都接着放原画，并叫它停下。每台服务器、每种 HDR 看一次，记到 App 关掉。请它压、连带看这一眼，一共最多等二十五秒。
  - **不算网慢的**：平均下来放得动、只是这一段码率高的（照真收到的字节算）；服务器愣着没给的（网盘开文件、刚开始转码）；手上还攒着一截、是手机转得慢的。朋友分享来的、文件夹、WebDAV 的不换也不压，照旧只换线路。
  - 换到别处的那一份打不开，回原来那一份，从那一秒接着放。
  - 压小的那一份放不了、接了两次都不行，或者服务器转得比放的还慢（`ExternalRelay.isLate`：时间都花在等它给，不是花在传），换回原来的；转不过来的，这次打开 App 不再请它压。「我的 › 播放 › 自动降低画质」（默认开；没加过这三种服务器的不列）关掉就只换线路。
  - 服务器转码的那几种接着看时，主列表里写着从哪一秒起（EXT-X-START），它直接从那儿转，不先转一遍开头。
- **断一阵也接着放**（`ExternalAhead.swift`）：正在放的那一部，网络给得比放得快时接着往前收，存在本机。还是原来那一条连接，不另开；头几段出去以后才开始，不跟开播抢；停着也接着攒。
  - **存多少**：最多约五分钟、1.5 GB，手机剩下不到 3 GB 就不再往里存。按流量计费、低数据模式、朋友分享来的、「网络速度」自己调到 25% 以下的，约一分钟、最多 150 MB。下载好了的、「文件」里的文件夹、详情页上先打开着的、备着的下一集不存；服务器转码的也不存。
  - **断了、跳着看**：没有网了从存着的接着放，音轨、片子自带的字幕也在；网回来从断掉的那个字节接上。跳得不远的从里面拿，不重开连接；跳远了从新的地方重新攒。攒够了、二十秒没人要就断开，不占着人家服务器的连接；服务器说要得太勤的（429）歇够了再要。
  - **不留东西**：文件一建好就从目录里除名，关播放器、换片、闪退，系统都会把地方收回去。写不进去、手机快满了就整个丢掉，照旧从内存里放。
  - MP4 / MOV 也从这里出，不再每次要一截就开一条连接；TS、AVI、光盘镜像读的也是这一份。
- **片头、片尾、分集**（`UI/Player/PlayerSkip.swift`、`EmbyClient+Chapters.swift`、`ExternalParts.swift`）：服务器有标记的，播放器右下出「跳过片头」「跳过前情提要」「跳过广告」「跳过片尾」「下一集」；前情提要和片头挨着的一次跳过两截，片尾的下集预告算片尾；有章节的出章节菜单。
  「播放」里的「自动跳过片头」（默认关；没加过 Emby、Jellyfin、Plex 的不列，片库的影片没有标记）开着时，自己放到片头、前情提要就跳过去，右下出五秒「返回片头」（`ExternalAutoSkip.swift`）；一起看里、小窗里不跳，人自己拖进去的不跳，回来看过的那一集不再跳。
  一季放完接服务器上的下一季。分成 CD1 / CD2 的影片接着放，进度按整部算（服务器是按文件记的：放完 CD1 就说整部看过了，本机不听它的）。
- **字幕**（用户要求 2026-12-23「emby 的字幕依然由 Cuven 代取 为用户提供字幕清洗」）：菜单里的先后和片库的影片一样：片子自带的 → Cuven 在线找来的中文「简体中文-(智能)」→
  文件旁边的（找到了在线的，就只当备用）→ 找来的别的语言。都清洗过（`Remux/SubtitleClean.swift`，和 Worker 的 `subClean` 同一套，改一边另一边也要改）；蓝光、DVD 的图形字幕（片子里的、旁边的 .sup）在本机认成文字（`Engine/EngineCaptions.swift`）。
  在线的由片库服务去找、对时间（`ExternalOnline.swift` 问 `/api/subs/ext`）。发过去的只有：TMDB / IMDb 编号、季和集、文件指纹（大小和头尾各 64 KB 加起来的一个数）、片长、帧率、片源种类（蓝光、网络版这类通用的词）、
  文件自己的字幕每句是什么时候（没有字）。打开影片时最多等列表 3 秒；下载的影片下完时也存一份。片库服务还没有这个接口时，和没有在线字幕一样。
- **两种语言一起看**（`ExternalDuet.swift`）：影片有中文、又有原声（没有就英文）的文字字幕时，菜单里多一条「简体中文 + English」。不翻译：两条现成的字幕在本机并起来，中文在上、原文在下，时间照中文的；选了才去取、才并，不耽误开播。
  已经是双语的、图形的、对得上不到六成的不列；取来以后才知道对不上的只给中文。系统的菜单只按语言起名字，所以标成 `mul`。
- **记住选过的音轨、字幕**（`Core/TrackMemory.swift`、`Core/TrackWatch.swift`、`ExternalTracks.swift`）：在播放器里亲手换过的，这部剧、这部片下次照旧，片库的影片也一样；选回首选项会挑的那条就忘掉。系统自己换的、重连、一起看里换的不算。只存在这台设备上，最多 300 部，退出登录就清掉。
  Emby / Jellyfin 的，报进度时带上正在放的是第几条音轨、字幕（对得准才带）；首选项是「自动」、本机也没记着的，用服务器上记着的那条（`EmbyClient+Tracks.swift`）。和文件自己的默认一样的、没标默认时服务器自己会开的头一条（Jellyfin 开头一条外挂的），看不出是不是人选的，当没说。
  要原文件时先不写 `SubtitleStreamIndex: -1`：写了它就不说人选过哪条；它因为字幕不给原文件的，再写上问一次。
- **下载**（`ExternalCopy.swift`、`ExternalSource.swift`、`Core/Precache.swift`）：原文件切成 32 MB 一截在后台下，旁边的字幕一起存，没有网也放得了。季菜单里能「下载这一季」：看过的不算，一集接一集地下，轮到哪一集才去问那台服务器；先说大约要占多少，放不下全部的，前面放得下的照下。服务器删掉了的，下载好的照样能放。管理员不让下载的不给下。
- **没有网时**（`Core/OfflineKit.swift`、`Core/OfflineArt.swift`、`External/ExternalStore+Offline.swift`、`UI/OfflineRow.swift`）：主页货架最上面多一排「已下载」，电影一部一张、下载了几集的一季一张；手在页上、翻到下面去时先不动。
  下载开始、下完时把片名、简介、全量资料、分集、海报、剧照、字标另存一份在系统不会清的地方，删下载时跟着删。取用时先看平常那几处，没有的才来这里拿；一张图只存一个尺寸，没有网时别的尺寸拿它顶上。
  用户自己服务器上的连清单那一条一起存，片头片尾、章节存在影片旁边（`marks.json`）。片库的影片下好以后，把会用的那条字幕也分段存下，放在最后做，不挡刚按下载的；一段要等好几秒的（文件里没有字幕索引，服务器要把影片重读一遍）不要了。
  按流量计费时一次打开 App 最多下约 400 KB 的图，低数据模式不下。
- **系统搜索和快捷指令**（`Core/SpotlightIndex.swift`、`Core/SpotlightTitles.swift`、`App/CuvenIntents.swift`）：片库的影片在系统搜索里找得到，点了打开详情页。交给系统的只有片名、原名、年份、简介和本机已有的小海报，编号是路径的散列；最多两千部，只补变了的，退出登录、换了人马上全部去掉。
  打开 App、片库一到就放，退到后台也接着放完；每次打开问系统一声还有几部，少了的（恢复备份、系统重建过索引）从头交；整批被拒的分小份再交，都不收的过一会儿再来。诊断日志里有 `spotlight:` 几行：只有部数和错误代码。
  快捷指令只有「继续观看」，走点通知那条路。名字编译时抄进系统，不包 `L()`，英文在 `Resources/en.lproj/Localizable.strings`。不做带影片参数的：发布版去掉了反射里的字段名，参数多半认不出。
- **详情页**（`ExternalMore.swift`）：服务器上的预告片、花絮、剧照，演员在这台服务器上的别的作品，同类的几部。「导演」「出品」能点进去：导演是他的别的作品，出品方是这台服务器上它的影片。滚到、点开才问，十分钟内不重问。
- **隔空播放**（`Core/AirPlayServer.swift`）：片子是电视自己来取的，它连不到 127.0.0.1。声音去了隔空播放的设备时，才在手机的局域网地址上另开一个监听，只给 `/e/<令牌>/…` 这一条路，
  从当前位置换过去；断开、关了播放器就收掉。HomePod 只有声音，画面留在手机上。
- **看过的**（`EmbyClient+State.swift`、`ExternalStore+State.swift`）：和用户自己的 Emby / Jellyfin 互通。在电视上看到哪儿，「继续观看」里从那儿接着放；看完了、标为已看 / 未看、收藏、从「继续观看」移除，两边一致。
  没有网时看的先记着，连上了补回去，服务器上更新的不盖掉。打开 App、下拉、回到前台时问一次，不定时去问。用掉的流量只记在这台设备上，不报；也不进服务运行情况的统计。
  自己的几台设备都开着时，这台停下、暂停、标了已看，别的设备马上去那台服务器重看一眼（`ExternalCloudNudge.swift`），不用等下次回到前台。
- **追剧**（`Core/NewEpisodes.swift`、`ExternalStore+Follow.swift`、`UI/NextAirCard.swift`）：最近 90 天看过、已经看到头的剧来了下一集，发一条本机通知「《剧名》第 2 季第 5 集可以看了」，点了打开那一季；跟「新片上架通知」同一个开关。
  不另外扫：自己的服务器看观看状态那一轮带回来的「下一集」，进库比看完上一集晚的才算刚到，换了更好的版本不算；片库看剧集表，集数多了的那一季才去取分集，中间缺着几集的等 6 小时再算。
  头一次（刚加进来的 WebDAV 也是）只记下；一集在一台设备上只说一次，一次来了几集只说头一集；两周以前进库的、在别处已经看到后面去的、从「继续观看」拿掉的不说。片库新的一季由「新片上架」说。
  后台刷新时，有剧看到头的服务器各问一个请求，至少隔 6 小时，几台一共等 10 秒，问不成就算了。刚到的下一集当天排在「继续观看」最前，只挪列出来的先后，记着的时间不动。
  这一季还没播完、播出的都有了的，剧集页分集那一排最后一张写「第 6 集 · 12 月 26 日播出」；日期不知道的、三个月以外的不写，也不说缺哪几集。
- **自己会说**（`ExternalStore+Live.swift`、`UI/ExternalLiveView.swift`）：那台服务器的页、上面某一部的详情页、有它的「继续观看」开着时，和它连一条 WebSocket。电视上看到哪儿、看完、收藏了，这里马上跟着变；库变了攒十秒重读一次最新的，一分钟最多一次。
  去后台就关，一次打开只试一回，连不上就和以前一样。仿 Emby 接口的、朋友分享来的、Plex 不连。Jellyfin 的令牌放在请求头里（12 起不认地址里的），Emby 只认地址里的；都不写进日志。
- **手机挑片，电视放**（`EmbyClient+Remote.swift`、`ExternalStore+Remote.swift`、`UI/ExternalRemoteView.swift`）：同一个账户在电视上开着 Emby / Jellyfin 的，长按影片、分集「在其他设备上播放」，从看到的那儿放起来，手机这一页就是遥控器：暂停、跳、停，「在此设备上继续」把它接回手机。
  平时没有这一项：打开那台服务器的页面时顺便问一句有没有这样的设备（见到了的十分钟里不再问，没见到的隔一分钟），见过才出现，三十天没再见到就收起来。只列这个账户自己的设备；遥控的那一页开着时三秒问一次，收起来就不问。
- **自己的 iPhone、iPad 互相遥控**（`Core/DeviceLink.swift`，2026-12-24 用户「我iPhone和ipad登录了但是我没有发现」）：两台登录同一个 Cuven 账户、都开着 App，就互相看得见。片库里的影片也能送过去，不用自己有服务器，不用在同一个网络。
  走账户的收件箱那条连接，房间服务只转一句「放哪一部、第几秒、暂停、跳、停」，不存（协议见 [watch/README.md](watch/README.md)「一台叫另一台放片」）。和上面那条合在同一张弹层里，同一台设备只列一次。
  那台自己接了下一集、换了一份片源，遥控器跟着；那边的人换了别的看，就不再动它。点开时它正放着这一部，直接是遥控器。自己服务器上的影片要同意了 Cuven Max Cloud 才能送；Plex、文件夹里的没有这一项。
  手机刚解锁、还没连上时按的暂停、停，连上了补说；断开过、停过的再叫它放，从刚才那一处起。被遥控着停下的那台二十分钟里不自动锁屏，不然连接一断就叫不动了。剧集的海报送的是接着该看的那一集（看到哪一季就是哪一季）。
  反过来，这台也能被点名（`ExternalStore+Summon.swift`）：iPad 上开着 Cuven Max 主页的，手机上能叫它放、当它的遥控器，Emby / Jellyfin 自己的 App 也行。只听这个账户自己说的；正一起看着的、整屏锁着的（数据迁移、更新、冻结）不听，看到哪儿也不动。
- **几处都有的**（`ExternalStore+Twin.swift`）：按同一个 TMDB 编号认，只看这台设备上已经知道的，不去搜。
  还没开播就打不开（连不上、文件没了、没有能放的），从同一个位置接着放片库里或自己别的服务器上的那一份：片长差 2% 以上的不要，画质一样或低一些的在前。服务器不让放的、限流的不换。
  放完了、手动标成已看的，自己别的服务器上的同一部、同一集也标成已看，没有网先记着；未看、收藏不带过去。
- **一起看、分享**（`ExternalShare.swift`；用户要求 2026-12-23「允许 emby 库也有一起看」「由分享人自行决定是否撤回分享令牌…默认…5天有效期允许用户调整期限5天/7天/30天/永久」）：片库里有同一部的，一起看放片库的；
  没有的，同意「Cuven Max Cloud」以后把这部电影、这一季分享到云端。云端没有能用的登录时，App 在那台服务器上另外登录一次（设备名「Cuven Max Cloud」），把令牌和清单交给它，由它转给朋友；别人看不到地址、账户和令牌。
  链接可以反复发，默认 5 天，可以改成 7 天、30 天、永久，随时能停；一起看结束不影响它。WebDAV、只在家里连得上的、家庭视频和音乐视频、整张光盘的文件夹不能分享。
- **朋友分享来的**（`ExternalGift.swift`、`ExternalLoan.swift`、`UI/SharedFilm.swift`）：点开链接、进了放着它的房间就收进来，有效期内和自己服务器上的一样用——在片库里、「继续观看」里、小组件里、能拿来发起一起看，只是不能下载。
  每份分享当成一台「服务器」并进片库；影片从房间服务取，票用 12 小时，不认了自己换。过期了先藏起来，对方改了有效期又会出来；停止分享了的就没有了。自己也加了那台服务器的，用自己的账户放。
- **Cuven Max Cloud**（以前叫「Cuven 云端」；`ExternalCloud.swift`、`ExternalCloudDoc.swift`、`UI/ExternalCloudViews.swift`、`UI/CloudDataSheet.swift`；用户要求 2026-12-23「一键同意不要分很多」）：交出去的有哪些列在一张白色的单子上（照 App Store「App 隐私」）；只问一次，「Cuven Smart Library」里只有一个开关，关掉就把云端存的全部删掉。同意以后：
  服务器（地址、登录凭证、挑过的库）加密存到房间服务，换设备登录时自动恢复；外接影片看到哪儿、想看存进账户数据的 `external`；云端每 6 小时看一次在不在线、有没有新加入的，新加入的发本机通知，最新的那一排回到前台时跟着重读；
  遥测只有服务器的种类和版本、快慢、放没放成和错误码，没有片名、文件名、地址。云端存什么、多久、怎么删见 [watch/README.md](watch/README.md)「Cuven Max Cloud」。
  云端说登录不认了的，这台设备自己看一眼，不认的用存着的密码登录一次，再不行才在名单里写要重新登录；被拦了、这台设备去看也一样的，写「服务器拒绝了访问」。换设备恢复时几台一起摆出来，最多三台同时登录，一台只登录一次（`ExternalStore+Restore.swift`）。说明以后出新的一版，以前同意过的那几样照旧能用。
- **几台设备之间**（`ExternalCloudNudge.swift`、`Core/CloudSync.swift`、`UI/WatchInvite.swift`；用户「我们是不是也可以ws加速」）：App 在前台时本来就连着的收件箱多说两样话：还有几台别的设备连着、刚写过哪几份。一台写好了进度、想看、播放设置，别的设备只拉那一份，几秒内跟上；服务器、分享变了由云端来叫。
  只有一台时不发。正放着影片时先不动进度，关了播放器再拉。里面只有固定的几个词和服务器的 8 位编号，没有片名、路径、地址，云端也不存。漏掉的，回到前台照旧自己拉。协议见 [watch/README.md](watch/README.md)「几台设备互相叫一声」。同一条连接上，一台还能叫另一台放片（`DeviceLink.swift`，见上面「互相遥控」）。
- **快速添加**（`ExternalPool.swift`、`ExternalPages.swift`；用户要求 2026-12-23「用户接入某个emby时这个emby的所有电影列表和logo列表和缓存和其它信息均要上传Cuven Max Cloud，当其它某个用户再填入相同的服务器域名时可以选择从Cuven Max Cloud直接拉取以达到快速添加」）：
  同意了「Cuven Max Cloud」的，App 把从 Emby / Jellyfin 取到的、每个库最新加入的影片交给云端（只收 https 的外网域名；不为它整库去扫）。
  存得很省（用户要求「因为库很大很大所以要用高明的方法尽量储存少的信息和内容，达到相同的效果」）：片名、海报、字标是公开的资料，片库服务按 TMDB 编号只有一份、所有服务器共用，每台服务器只记「哪个库里有哪些编号、怎么排」，
  一部约 5 个字节；没写编号的才带片名和年份。别人填同一个域名、用自己的账户登录成功以后，
  打开「从 Cuven Max Cloud 快速添加」就直接拿来用，不用挑媒体库、也不用一排排等。账户、地址、观看进度、家庭视频不在里面；云端先拿这个人自己的登录去那台服务器问一次，只给 TA 看得见的库。
  关掉云端、移除这台，这个人交上去的跟着删掉。每个库的第一页本机也存一份，下次打开服务器页先出它、再换新的。
- **转码库**（`ios/Vendor/CuvenTx/build.sh`）：把 FFmpeg 6.1.1 精简到只剩这几种解码器和 AC-3 编码器，编成 xcframework。CI 里编一次、按脚本和 `audio-tx/tx.c` 的内容缓存；
  没编出来时 App 照样能编（`CUVENTX=YES` 才链接进去，见 `link.yml`），只是这几种音轨改请服务器转码。
- **解码库**（`ios/Vendor/CuvenVx/build.sh`）：另一份精简的 FFmpeg（7.1.6，拆容器、解画面、去隔行），做法一样（`CUVENVX=YES`）。它读的是用户服务器上随便什么文件，要跟着 FFmpeg 的安全更新走，
  所以和上面那份分开；两份都只露自己的几个函数，名字不会撞。没编出来时，TS、AVI 这些和以前一样请服务器转码，WebDAV 的不收进片库。
- 测试：`tests/external.mjs`（带上 `CUVENTX_LIB`、`CUVENVX_LIB` 就连两个库一起查）、`tests/emby.mjs`、`tests/webdav.mjs`、`tests/remux.mjs`、`tests/remux-mp4.mjs`、`tests/remux-audio.mjs`；登录（密码、代码）、权限、换线路在 `tests/login.mjs`；服务器的页面（榜单、补封面和字标、几排、记着的排序）在 `tests/browse.mjs`；合并、同步、上报的规矩在 `tests/ios/external.mjs`，小组件、链接在 `tests/ios/links.mjs`，云端那一半（几台设备互相叫、好几台一起恢复、线路跟着改）在 `tests/ios/cloud.mjs`；记住音轨字幕的规矩在 `tests/ios/tracks.mjs`，网速撑不住时播放器怎么一步步来在 `tests/ios/ease.mjs`（服务器真的压没压在 `tests/live.mjs`），双语字幕单独查加 `EXTERNAL_ONLY=duet`，断断续续的线路加 `EXTERNAL_ONLY=ahead`（卡几回、开几条连接、每段内容、磁盘满、关了留不留东西），留着文件头的加 `EXTERNAL_ONLY=heads`。
  Plex 在 `tests/plex.mjs`（假的 plex.tv 和 Plex 服务器在 `tests/plex/server.mjs`，故意严；步骤在 `tools/typecheck/src/plex.swift`）；文件夹当片库在 `tests/folder.mjs`（和放在 WebDAV 上的一段不差、拔硬盘、书签坏了、又大又深、怪名字、共享卡死；带上 `APP=<MAIN=folder 编出来的 app>` 连片库那一层一起查）；没有网时的那一套连着真的服务器走一遍在 `tests/offline.mjs`（先 `MAIN=offline bash tools/typecheck/check.sh`；不写 `BASE` 的只走「只有片库的人」那一段，片库服务是假的），规矩在 `tests/ios/kit.mjs`；追剧在 `tests/follow.mjs`（步骤在 `tools/typecheck/src/follow.swift`），哪一集算刚到的、哪天播的规矩在 `tests/ios/follow.mjs`；实时更新、处处已看、换另一份、遥控电视（一台真的登录着的假电视）在 `tests/live.mjs`（要一台 Emby 和一台 Jellyfin；Linux 上 libcurl 要带 WebSocket 支持）。

### 界面语言（中文 / 英文，`Shared/L10n.swift`）

用户要求（2026-12-21）：「允许 APP 内切换语言，完善英文体验」。

- **源码里的界面文案照旧写中文，外面包一层 `L("…")`**；英文在 `ios/Shared/L10n/L10n.en.json`，用中文原文当键。
  中文界面原样返回，英文界面查表（表里没有就还是中文）。不走系统的 `Localizable.strings`：那样换语言要重启才全。
  - 带插值的照常写：`L("共 \(n) 集")`，表里的键是 `共 %@ 集`（插值的位置一律 `%@`）。英文那一句里 `%@` 按顺序填，
    要换顺序写 `%1$@`、`%2$@`；单复数写 `%@ {episode|episodes}`（看前面刚填的那个数是不是 1）。
  - 同一句中文在不同地方要译成不同的英文：`L("关闭", "off")`，表里的键是 `关闭##off`。
  - 存成数据的中文（枚举的原始值、服务器给的类型名）不包，显示的地方用 `L10n.t(x)` 查表。
  - 片名、类型、季：`Meta.displayTitle`、`Series.displayTitle(_:)`、`Meta.genres`（给人看的；归类、查找用 `genreNames`）、`Series.seasonText`。
  - 日期、数字的格式器一律用 `L10n.locale`，不写死 `zh_CN`。
- **换语言马上生效**：`L()` 每次都读一下一个 `@Observable` 的版本号，`body` 里用过 `L()` 的视图换语言时自己重画。
  所以界面文案要在用的时候现算：写在 `static let`、全局常量里的不会跟着变（`tools/l10n/l10n.py stale` 会列出来）。
- **系统那一层**：`Info.plist` 的 `CFBundleLocalizations` 和 `Resources/*.lproj/InfoPlist.strings` 让系统把 App 认成中英两种语言
  （权限说明有两份；系统「设置 › Cuven › 语言」里也能选）。App 里选了语言会写进这个 App 的 `AppleLanguages`，系统自己的界面下次启动跟上。
- **小组件**是另一个进程：App 把当前语言写进共享的 `shelf.json`（`WidgetShelf.lang`），小组件照着来。
- **加新文案时**：写 `L("中文")`，在 `L10n.en.json` 里加一条英文，然后跑一下

  ```
  python3 tools/l10n/l10n.py check
  ```

  它会列出缺英文的句子、占位符对不上的、新出现的没包 `L()` 的中文（逻辑用的、日志里的中文跑 `baseline` 记成基线）。CI 里也跑这一步（只标警告，不拦编译）。
- **服务器给的内容也跟着界面语言**（用户要求 2026-12-21「服务器给的内容也英文化」，Stream v25.25 起）：
  - 英文界面问元数据时带 `lang=en`（`ContentLanguage.current`，`Core/API.swift`）：简介、演职员、分集名、人物页、字标、海报是英文的。
    回包没有 `lang` 记号（片库还是旧版）就记下来，这次启动不再带，照旧显示中文的。
  - 片库的元数据中文、英文各存一份（`MetaPair`；磁盘上是 `metas.json` / `metas.en.json`、`series-metas.json` / `series-metas.en.json`）。
    界面上用的是「当前语言的在上、另一种垫底」：换语言时片库不会空一下，英文那份后台补齐。`Meta.title` 两种语言都是中文名（当键用）。
  - 「请求添加」目录和请求中心里的片名：`CatalogArt.shared.title(…)`，英文界面下换成 TMDB 的英文名（按编号问来的，没问到之前先显示中文名）。
  - 「一起看」：房间里传的片名是中文名，各人的 App 拿路径在自己的片库里认出这一部、按自己的界面语言显示（邀请卡也带着路径）；
    服务器报错的原话、音轨和字幕的名字（「简体中文（粤语）」「英语 · 立体声」）查英文表（`L10n.t`，末尾带括号的括号里外各查各的）。
    分享出去的邀请页按浏览器的语言出中文或英文（`watch/worker.js`）。
- 还是中文的地方：短剧（按 2026-12-16 的要求内容固定简体中文）；账户服务（不在这个仓库）发的邮件和它的出错提示；
  片源自己起的轨道名；TMDB 上没有英文资料的影片。

### 后台锁定所有人的 App（`Core/MaintenanceLock.swift`，build 887 起）

用户：「允许后台锁定所有人的App 显示 Cuven Max正在进行内部数据迁移 请等待片刻」。security.cuven.us「片库」页锁定以后：

- App 开着时每分钟问一次 `GET security.cuven.us/v1/app/status`（锁着时 15 秒一次，回到前台马上问），回 `{ lock: { title, message, at } | null }`。
- 锁着就在最上层另开一个整屏窗口盖住（播放器、弹出来的页面都盖住），正在放的停下，键盘收起；解了自己淡出，App 接着用。
- 底图是用户给的那张（黑底上糊开的 Cuven max，`Assets.xcassets/MigrationBackdrop`），慢慢呼吸；中间是后台填的标题和说明（默认「Cuven Max 正在进行内部数据迁移」「请等待片刻」）。
- 上一次的结果记在本机（6 小时内有效）：锁着时重开 App 一出来就盖上。控制台里放行的账户（App 带登录令牌问）照常能用。

### 播放稳定性（`Core/Player.swift`）

- **出错先分类**：网络 / HTTP 的错自动恢复，不动兼容档位。格式的错，起播前先一档档往上试兼容，再换同一部规格更低的版本。
  媒体服务重置就换一个播放器。别的错直接提示。
- **自动恢复**：从断的那一刻重新取片源（新签名、新主列表、新 item）接着放。画面留在屏上，上方一小块提示
  「网络不稳定，正在重新连接…」（断网时是「网络已断开，恢复后自动继续」）；原来停着的，接上以后还停着。
  最多 4 次，退避 0.5 / 2 / 5 / 10 秒，好好放满一分钟次数从头算；断网先等网回来（最多 90 秒）；从第二次起换一条线路。
  次数用完才停下来问「重试 / 关闭」。
- **看门狗**：每 5 秒看一次。片源在等，却位置没动、缓冲没长、也没收到数据：开播后 20 秒（起播前 25 秒）就走恢复。
  数据还在慢慢进来的不算卡死。不用 `playImmediately` 强行放：音轨单独一路时，那样只有声音在走、画面停在一帧。
  2 分钟里卡 3 次，就看看有没有更快的线路。
- **掉帧保护**：2 分钟里两次一次掉 24 帧以上，而且是硬撑着放的（开着兼容、旧机型、机身已经很热），这部片又有规格更低的版本，
  就换过去（「画面跟不上，正在换成更流畅的版本…」），每次播放最多换一次。新机型、不热的只记不换。
- **静音时照样出声**（`Core/PlaybackAudio.swift`）：声音走系统的「影视」那一类，静音拨片、静音模式不影响。启动时设一次，
  点开影片、直播、短剧、预告片时再看一眼，系统的媒体服务重启、类别被换掉时马上设回来；「报告问题」里带着当时的样子。
- **后台与画中画**：在后台（锁屏听声音、画中画盖在别的 App 上）出错，先停下，回到前台再收起播放器、再提示。
  同一次出错只提示一次。
- **本机代理**：端口尽量一直是同一个。App 挂起时监听被系统收掉，回到前台马上重开；真换了端口，播放器从当前位置重新接上。
  本机的分段出之前先看一眼对不对，空的、坏的删掉重取。还没回给播放器就遇到断网、超时、5xx，隔一会儿再取（约 20 秒内）；
  签名过期就重签。回到一半断了，直接掐断连接，不让半截分段被当成完整的。字幕取不到给一份空的。
- **播放器诊断**（账户与设置 › 播放 › 播放器诊断：关闭 / 基本 / 基本 + 画面帧检测，`Core/PlayerDiagnostics.swift`）：
  画面左上角一小块字，写着时间与状态、片源走哪条线（只写主机名）、视频格式、音轨字幕、缓冲、码率与丢帧、错误、自动恢复、
  机身温度和最近 12 条播放器事件。「画面帧检测」再挂一路取帧输出，看解码出来的最新一帧落后声音多少、多久没有新帧（杜比视界不挂）。
  不显示片名、路径、带签名的地址和账户信息；关着的时候什么都不挂。真机上遇到问题，打开它截图反馈。

### 打包与 CI

- **IPA**（`.github/workflows/ios.yml`）：推到 `main`、`claude/**` 或 `cuven/**`、改动落在 `ios/**`、`audio-tx/tx.c`（App 里的音频转码也用它）或工作流本身时自动跑，也可以手动运行。打包前给 App 和小组件扩展 ad-hoc 签一遍、写进 App Group 权限（`ios/Entitlements/`）：重签工具和 TrollStore 才认得出小组件要和 App 共用目录。
  在 `xcode-27` 构建机上用 XcodeGen 生成工程，`xcodebuild archive`（Release、不签名），打成 `Cuven-unsigned.ipa`，构建号是这次的运行号。
  产物在三个地方：这次运行的 Artifacts（`Cuven-ipa-<运行号>`）；`refs/ci/ios-ipa/<分支>`（不是分支，只留最新一次）；
  `main` 上的构建另发 Release「ios-latest」。在会话里取 IPA：
  `git fetch origin refs/ci/ios-ipa/<分支> && git show FETCH_HEAD:Cuven-unsigned.ipa > Cuven-unsigned.ipa`
- **安装**：未签名的 IPA 要用自己的 Apple ID 重签：AltStore / SideStore / Sideloadly（免费 Apple ID 的签名 7 天过期，到期重签；
  付费开发者账号一年），或者在支持的系统版本上用 TrollStore。
  App 自己会提前说（`SignatureExpiry.swift`，日期读包里的 `embedded.mobileprovision`）：前一天发一条本机通知，最后 48 小时「我的」页最上面有一行；
  AltStore / SideStore 装的不说：它们自己续签、自己提醒，续签以后包里的日期也不会变。
- **本地开发**：`brew install xcodegen && cd ios && xcodegen generate && open Cuven.xcodeproj`（工程文件不进仓库）。
- **截图工作流只在手动运行时跑**（主人的规定：平时推送不截图，改完直接编 IPA 在真机上看）：
  - `ios-preview.yml`：在模拟器里连生产接口把主要页面走一遍（`TourTests.swift`）。仓库是公开的，真实片库的截图默认不上传，
    手动勾选「上传截图」才上传、3 天后删。iPhone Duo 用演示数据跑（`DuoDeviceTests` / `DuoUnfoldedTests`），截图提交到
    `refs/ci/ios-preview-demo`，展开版面在 iPad mini 上跑，提交到 `refs/ci/ios-preview-ipad`。
  - `ios-ipad.yml`：iPad（A16）、iPad Pro 11 / 13 寸的版面（`PadLayoutTests`），提交到 `refs/ci/ios-ipad/<分支>`。
  - `ios-dissolve.yml`：清除缓存动画、请求中心的传输卡、登录首页（`DissolveTests`、`RequestFlowTests`、`LoginLandingTests`），
    提交到 `refs/ci/ios-dissolve/<分支>`。
  - 启动参数：`-CuvenDemo YES` 用演示数据（片名、海报、字标都是本地合成的，不连服务器、不能播放）；
    `-CuvenSkipLogin YES` 跳过登录，只在 Debug 构建里认。
- **Windows**（`.github/workflows/windows.yml`）：推到 `main` 或 `claude/**`、改动落在 `windows/**`、配对用的 `web/pair-density.png` /
  `pairing/model/cpc1-spec.json`（或工作流本身）时自动跑，见 [windows/README.md](windows/README.md)。

### 加固（防分析 / 防拆包）

发出去的是**未签名 IPA**，各人用自己的 Apple ID 重签。它没有 App Store 分发时才有的 FairPlay 加密（那是商店处理时才加的，`cryptid=1`），
重签也不会加——所以二进制的 `__TEXT` 是明文，谁拿到包都能静态扒、挂调试器、注入 dylib 拆包。想「像 App Store 那样把 IPA 加密」在
侧载场景下做不到（没有越狱就没法在设备上解密并加载自己加密过的代码）。能做的是把「照着这个包分析 / 重打包 / 挂钩」的门槛抬高，分四层：

- **编译期剥符号**（`ios/project.yml`，只在 Release / 归档生效，Debug、预览、模拟器不动，不影响本地开发与 CI 截图）：
  - 主程序 `STRIP_STYLE=all` + `STRIP_SWIFT_SYMBOLS` + `DEPLOYMENT_POSTPROCESSING`：函数名、局部符号、调试符号都剥掉（只剥 App 主程序，内嵌框架靠自己的导出表动态链接，不碰）。
  - `SWIFT_REFLECTION_METADATA_LEVEL=without-names`：去掉 Swift 反射元数据里的字段名（`class-dump` / 运行时内省最有用的那部分）。
    用 `without-names` 不是 `none`——结构元数据还在，SwiftUI 照常刷新。工程里没有任何 `Mirror(reflecting:)` 依赖字段名，所以安全。
    **万一真机上界面刷新出问题，第一个回退它。**
- **字符串混淆**（`ios/Cuven/Core/Obfuscation.swift`，由 `tools/harden/genobf.py` 生成）：后端主机名（`security` / `watch` / `tj` / `probe` /
  `feedback` / `stream` / `pass` 这些子域）以异或字节存进二进制，运行时第一次用到才还原，`strings Cuven` 直接 grep 不出后端拓扑。
  改主机名就改脚本里的 `ENTRIES` 再跑 `python3 tools/harden/genobf.py`（会就地覆盖那个 `.swift` 并自检往返）。调用点在 `API.swift`、
  `Security.swift`、`WatchParty.swift`、`Requests.swift`、`Feedback.swift`、`Telemetry.swift`、`RuntimeUpdate.swift`、`PassPro.swift`，都换成了 `Backend.*`。
- **CI 二次剥 + 自查**（`ios.yml` 的「加固」步，在 ad-hoc 签名之前）：归档出来的主程序再 `strip` 一遍兜底，并打印剥了多少符号、
  后端主机名有没有漏在二进制里（漏了只报警告、不拦）。
- **运行时**（`ios/Cuven/Core/Hardening.swift`，开机在 `CuvenApp.init` 叫一次；模拟器、`-CuvenDemo YES` 不启用）：
  - **反调试**：`ptrace(PT_DENY_ATTACH)`，挡住事后用 lldb / debugserver 挂上来（Release 才做；对正常用户是空操作）。
  - **认出被注入 / 挂钩**：已加载镜像里出现 Frida、Substrate 这一类越狱注入框架的名字，或设了 `DYLD_INSERT_LIBRARIES`——
    正常、没动过的包里绝不会有，所以这是**零误报**信号。`Hardening.enforce` 开着时（默认开），一旦认出就让网络请求**就地当成连不上**
    （复用 App 本来就有的「连不上」那条路：登录、播放都走不动，但界面不崩、不弹新东西）——破解 / 拆包几乎必走注入这步，这一下就把挂了钩的包挡在门外，
    而正常用户永远碰不到。要整个关掉把 `enforce` 改成 `false`（一行）。
  - **认出越狱**：常见越狱痕迹（文件、能不能写沙盒外）。越狱本身有误报可能，所以**只记一个旗标、不拦任何功能**。

诚实地说：客户端混淆和自查只防「照着二进制随手分析 / 重打包」，决心够大、拿着二进制的人仍能还原（key 也在包里）。所以**真正的机密
（口令、胡椒、刷新令牌）从来只在后端和钥匙串**，App 这头本就不留——加固是在这条正确前提上再抬门槛，不是拿它当保密手段。

## Stream Worker（`Stream_v25.js`）

单文件 Worker，没有构建步骤。片库、元数据、播放都在这里；每个版本改了什么，写在文件开头的注释里。

| 接口 | 做什么 |
| --- | --- |
| `/stream`、`/stream/<文件名>?path=` | 直链：Range、上游对冲、静默重连；MP4 / MOV 带 `safari=1` 时就地改 FourCC |
| `/hls/<exp>.<sig>.<path>/master.m3u8` 及其下 | MKV → fMP4 HLS；同一前缀下的 `info.json` 是识别结果 |
| `/api/stream-sign?path=` | 换签名直链，多回一个 `hls` 字段 |
| `/api/all`、`/api/list?path=`、`/api/gen`、`/api/refresh` | 片库清单（带库指纹）、某个文件夹、库版本指针、手动刷新（5 分钟一次，带后台口令的不限） |
| `/api/tmdb`、`/api/tmdb-batch`（POST）、`/api/tmdb/season`、`/api/tmdb/person` | TMDB 元数据；批接口认文件名，也认 `{ id, type }`（v25.6）。带 `lang=en`（批接口写在请求体里）要英文那一份（v25.25，见下面「v25.25：内容语言」） |
| `/api/tv`、`/api/tv/episodes?path=` | 剧集表、分集表 |
| `/api/atv/hero`、`/api/atv/art`（POST）、`/api/atv/lookup`、`/api/atv/search` | Apple TV 素材 |
| `/api/featured`、`/api/now-playing`、`/api/imdb/video`、`/api/coming-soon/remind` | 网页版用的推荐、院线、预告片、上映提醒 |
| `/api/subs`、`/api/subs/vtt`、`/api/subs/status` | 字幕列表、转 WebVTT、在线字幕服务状态 |
| `/api/subs/ext`、`/api/subs/ext/vtt`（GET / POST） | 用户自己服务器上的影片的在线字幕（v25.49）：按编号、文件指纹找，见下面 v25.49 |
| `/api/auto/sync`（POST） | `/auto` 马上收录、按追踪码 / TMDB 编号找位置 |
| `/api/edge`、`/api/edge/ping?b=` | 入口自检（colo、RTT、入口清单）、测速探针 |
| `/api/app/runtime` | App「获取软件更新」的运行时配置（v25.7） |
| `/api/dupes`、`/dupes` | 重复影片列表、页面（只看，清理在后台「片库体检」） |
| `/api/admin/lib/*` | 后台用的：锁定、文件夹、Dropbox 账号（含 `/auto` 从哪个号读，v25.35 起）、清理和还原；一律要后台口令 |
| `/api/dupes/prune`（POST，要 `confirm`）、`/api/dupes?mail=1` | 清理、把报告发到邮箱；要后台口令（`Authorization: Bearer <OS_ADMIN_TOKEN>`，v25.34） |
| `/dbx/webhook` | Dropbox 变更推送（Dropbox 自己的签名） |
| `/health` | 健康页，不用登录（所以不写是谁的账号） |
| `/`、`/watch` | 自带的首页与播放页 |

定时任务（`scheduled`）：增量预热片库（约每 30 分钟做一次全量对账）、剧集表、每天一次的重复影片巡检。

### MKV → HLS 链路

| 环节 | 做法 |
| --- | --- |
| 入口 | `/hls/<exp>.<sig>.<path>/master.m3u8`（签名写在路径里，与 `/stream` 同一枚 HMAC 签名） |
| 索引 | 读文件头 + Cues + 首簇（3~4 个小 Range），按文件 `content_hash` 缓存 |
| 分段 | 以视频关键帧为界（目标 6 秒，起播前两段 2s / 4s），每段只回源自己那段字节 |
| 回源 | 每段开头 1 MB 直通（压低首字节），其余按 4 MB 切片并行取（默认同时 3 片，`HLS_WINDOW` 可调） |
| 预取 | 第 k 段取完后，后台把第 k+1 段取进边缘缓存；主列表一到就先取第 0 段。播放器来要时：缓存里有就直接出，预取还在半路就等它写完再出（不重复回源）；拖动回看也从缓存出 |
| 缓存 | 只缓存完整写完的段：数据写在一次性的键下，整段正常写完才把「指针」写到这一段的固定键上，半截的数据永远读不到。请求之间只读彼此的进度数字，不跨请求等待 Promise、不共享流；每个 isolate 同时只跑一路预取 |
| 视频 | H.264、HEVC、AV1。不转码，负载零拷贝直通；DTS 由 PTS 与 SPS 重排深度推出，跨分段连续 |
| 参数集 | `CodecPrivate` 里的 hvcC / avcC / av1C 齐全时一个字节不动地用。不齐时（参数集只在码流里的 hev1 / avc3 风格流、整个 `CodecPrivate` 都没有、长度前缀宽度写错）从片头几帧里把 VPS / SPS / PPS（AV1 是序列头 OBU）捞出来，与配置里的按编号合并去重，按 SPS 的 profile / tier / level 重建配置盒（`hvc1` / `avc1` 要求参数集都在配置盒里，苹果只认这一种）。帧里是 Annex B 起始码的，出分段时就地转成 4 字节长度前缀。凑不齐时直接说缺了哪几个 |
| 不支持的编码 | MPEG-2、VC-1、MPEG-4 Part 2（DivX / Xvid）、VP8、VP9、Theora、ProRes 等进不了系统播放器：播放页直接说是哪种编码、建议用 VLC 打开直链 |
| 杜比视界 | P5 → `dvh1`+`dvcC`；P8.1 / 8.4 → `hvc1`+`dvvC`+`SUPPLEMENTAL-CODECS`（`db1p` / `db4h`）；**P7（UHD 蓝光双层）逐帧丢弃增强层并把 RPU 改写为 8.1** |
| HDR | 依 MKV Colour、HEVC / H.264 的 SPS VUI、AV1 的序列头写 `VIDEO-RANGE` 与 `colr` / `mdcv` / `clli`（MKV 没写 Colour 的 HDR 片不会被当成 SDR） |
| 音频直通 | AAC、AC-3、E-AC-3（含 Atmos：`CHANNELS="16/JOC"`）、FLAC、ALAC。默认音轨复用在视频分段里，其余为备选音轨 |
| 备选音轨顺路 | MKV 里音视频交错存放：换到别的音轨后，这条音轨的每一段原来都要把这段字节从 Dropbox 再读一遍、再解析一遍（视频那一遍已经读过），而且从不进缓存。现在有人在听某条备选音轨，就记下来（90 秒没人再要就作罢），之后视频那一遍（直出 / 预取）把它的块一起收下、按原来同一套规则切好写进缓存，音轨请求先等它；视频段已经在缓存里时不等，自己读一遍切好也进缓存。真实 workerd 里 3 分钟多音轨 HEVC 换音轨看一遍：Dropbox 读 237 MB → 122 MB，再看一遍 0 MB；切出来的音轨分段与原来逐字节一致 |
| 音频转码（可选） | DTS、TrueHD、Opus、Vorbis、MP2/MP3、PCM → AC-3 5.1（640 kbps），需要 `audio-tx` Worker |
| 字幕 | 内封 SRT / ASS（含 zlib 压缩）、同目录外挂 `.srt/.ass/.vtt` → 分段 WebVTT（带 `X-TIMESTAMP-MAP`），中文（简体优先）默认开启。没有字幕 Cues 的文件：字幕块在转视频那一遍顺手收下，不再为字幕把整段视频重读一遍 |
| 提效（2026-11） | 用 `tests/bench.mjs` 把样片的每一段都切一遍、量 CPU 后改的几处热点：① 解析 MKV 块时数据已经在队列里就同步往下走（一个元素头原来要 await 三四次，一段几千个块，微任务的来回比解析本身还贵），SimpleBlock 的块头在第一次看的 16 字节里就认出来，不再取第二次；② 杜比视界 P7 的 RPU 改写：同一个镜头里相邻帧的 RPU 往往逐字节相同，同样的输入直接用上一次的输出（比一遍字节，省掉整套位级解析、改写、重算 CRC）；③ 出口不再把每个分片整块拼成一个大缓冲再交给响应流：≥ 16 KB 的切片原样交出，零碎的攒到 64 KB 再拷，4K 片源每段少拷几十 MB、峰值内存少一整个分片；④ HLS 令牌验过一次就在 isolate 里记到过期，同一次播放的几百个请求不再各算一遍 HMAC。测试台上 Worker 自己的 CPU 合计降了一半多（3 分钟多音轨 HEVC + 96 秒杜比视界 P7 + 两部短片：1.7 s → 0.78 s；杜比视界那部 −59%，样片里相邻帧的 RPU 重复得多），真实 workerd 里每一段输出与改动前逐字节一致 |

播放页（`/watch`）、首页弹窗和前端站内播放器在 Apple 的原生播放器（macOS Safari，以及 iOS / iPadOS
上的所有浏览器）里打开 MKV 时自动走这条链路。徽章按码流实测显示（Dolby Vision / HDR10 / HLG）。
签名过期或文件被替换时，会换新签名并从原位置重载。
其它浏览器、MP4/MOV 文件仍走 `/stream` 直连（v24 的 FourCC 热修补照旧生效：`hev1` → `hvc1`、`dvhe` → `dvh1`，
但只在 hvcC 里带齐 VPS / SPS / PPS 时才改名 —— 参数集只在码流里的流改了名，苹果的解码器反而彻底拒播）。新版桌面 Chrome 虽然也
声称支持 HLS，但只要 `CODECS` 里有一个它解不了的编码（例如备选音轨的 `ac-3`）就整条拒播，
杜比视界、AC-3 / E-AC-3 它也解不了，所以不给它 HLS；它能直接播放 MKV。

调试用：`/hls/<token>/info.json` 返回识别结果（编码、HDR / 杜比、各音轨是否可播 / 是否转码）。

### v25.12：外挂字幕只当备用

用户要求「外挂字幕为备用选择」（接着 v25.11）：

- 同目录的外挂字幕（`.srt / .ass / .ssa / .vtt`）和网页的「挂载本地字幕」都放回来，但外挂字幕只是备用：
  照样在字幕菜单里，名字后面带「（备用）」，排在内封和在线（API）那条后面；直连的 `/api/subs` 里在线那条排前面，外挂的带 `backup: true`。
- 默认打开哪一条：内封的中文（简体优先）→ OpenSubtitles API 找来的中文（App 里的「智能字幕」）→ 内封的繁体 / 粤语
  → 外挂的中文（前面都没有时才轮到它）。外挂的中文不再算「片子自带的简体」：起播照样等在线那条（最多 `OS_WAIT_MS`）。
- 网页版（`web/index.html`）直连时也一样：在线的中文优先，外挂的中文只在没有在线中文时默认打开。
- 在线那条的自动对齐照旧：内封字幕优先，再外挂，最后 OpenSubtitles 上同哈希的字幕。

### v25.26 – v25.33：片库自动清理（重复的电影、缺集的季、同一季有好几份）

用户：「允许自动化系统自动处理重复的电影保留规格较高的那一份电影删除多余的那份，自动处理删除季里缺集的剧集。」

分两半：security.cuven.us 的「托管：片库自动清理」每小时挑一次，管一天的上限、记录和撤销；这个 Worker 按 Dropbox 现在的样子一条条再核对，对得上才删。
原则是**说不准就不删**：问不到 Dropbox / TMDB、量不出片长、数不清集数，都不删，原因写在 `held` 里。代码在 `Stream_v25.js` 的「片库自动清理（v25.26）」那一节（`libClean`）。

**会删的只有三种**

| 种类 | 删什么 | 一次最多 |
| --- | --- | --- |
| `movies` | 同一部电影有几份，留规格最高的，删别的 | 核对 40 对 |
| `seasons` | 目录名写着一共几集（`[全10集]`、`Full-10`、`E01-E10`）、现数确实不够的季，整个目录删 | 10 季 |
| `dups` | 同一季有好几份，留一份齐的、规格不低的，删别的 | 6 季 |

规格和 App 同一套（`appSpecRank`）：分辨率 → 动态范围 → 音轨 → REMUX，一样高比体积。电影有一个例外：4K 原盘（REMUX）胜过 4K 压制版，除非压制版写着杜比视界 / HDR10+、音轨更好或者体积更大（`cleanRemuxWins`）。

**一定不删的（三种都一样）**

- 片库锁着，或者读不出锁没锁：整个请求回 423；核对完才锁上的，动手前也会停。
- 名字（上面的文件夹也算）写着正版 / 授权 / licensed / YUJIELAB 的：特意放的那一份。
- 版本不一样（导演剪辑、加长、未删减、IMAX、黑白版……），要删的写着留下的没有的语言，留下的是枪版 / 抢先版 / AI 放大的。只写在文件夹上的也算。
  （缺集的季只有同一季另有一份全的才比这一条。）

重复的电影、同一季几份的，再加三条：

- 要删的规格更高；要删的是 REMUX、留下的是同分辨率的压制版；要删的没写分辨率、又比留下的大（可能是原盘）。
- 留下的那份不在片库里了。
- 同一份又要留又要删。

**电影还要核对**（`cleanNames`、`cleanDirs`、`cleanSameFilm`）

- 文件名自己得对得上：片名、年份一样，分卷（CD1、上下部）、第几部不冲突，不像剧集，不是预告 / 样片。TMDB 编号一样不算数；请求添加打的记号（`[auto-m编号-r…]`）两边都有、不一样，就不是同一部。
- 两份都不小于 `DUPE_MIN_MB`（默认 200 MB），留下的不小于要删的十分之一；`/auto` 里的，3 天内刚传进来的不动。
- 两份都现问一次 Dropbox，大小要和清单一样。内容一个字节不差（`content_hash`）的直接算同一部，下面不用看。
- 量片长、看音轨（mkv 读开头，mp4 / mov 读 `moov`）：片名年份都对得上的，片长差不超过 90 秒（或 1.5%）；片名写法不同、或者没写年份的，两边各按自己的名字问 TMDB 得是同一部，片长差不超过 10 秒（或 0.2%）。
  mkv 里要删的有留下的没有的中文 / 粤语音轨，或者两份没有一种音轨一样，不删。

**缺集的季还要核对**

- 现列一次目录数集数，一个文件装几集的（`S01E01-E02`、`第1-2集`……）按几集算（`cleanEpSpan`）。
- 数不准的不删：有认不出集号的文件、写着好几季、季号和目录名对不上、隔一集才有一个文件、一个目录装好几季、下面还有别的季、目录名写着番外 / OVA。
- 3 天内有新文件的不删。
- 同一季**另有一份核对过是全的**：版本、语言、音轨都对得上，残的那份里的特别篇、花絮、外挂字幕 / 音轨、不认的大文件，全的那份也都有，就删残的。这里不比规格：残的那份是 4K、全的是 1080p，也删残的。
- **没有全的**，再多看几样，有一样就不删：
  - 目录名写着更新至 / 连载、上半季 / 第几部分；
  - 和同一季别的目录合起来是齐的、算上特别篇就齐了、重复的集号可能正好补满、按 TMDB 已经齐了；
  - 目录里有特别篇、花絮、不认的大文件；
  - TMDB 上没播完、最后一集播了不到 14 天、问不到，或者年份、集数对不上（可能认成了同名的另一部）。

**同一季有好几份怎么挑**

- 后台只在「看着都齐」的几份里挑：先比规格（同上），再比集数、体积，都一样的留名字里没有「 (1)」的。不直接删，先提一个决定，留一天能否决。
- 这边两份都现列一遍（`cleanSeasonScan`）：是同一部剧的同一季；留下的那份现数是齐的，要删的每一集、特别篇、花絮、外挂字幕它都有；它规格最低的那一集也不低于要删的最高的一集；
  规格一样时不比要删的小一半以上，没有哪一集小到不足十分之一；两份都写了集数的得一样；两边 3 天内都没动过。
- 再拿中间那一集量一次：音轨不能少；认不准是同一部剧的（没有追踪码、年份也对不上），片长差不能超过 10 秒。

**怎么删、怎么还原**

- 动手前每一条最后再看一眼：锁、留下的那份、要删的有没有换过（电影比 `rev`，季比目录里每个文件的 `rev`）。
- 删 = Dropbox `files/delete_v2`，进回收站，30 天内能还原。第一次没等到准话、再问说没有了的，算这一次删的；还问不出来的写 `unknown`，后台下一轮再对。删完摘快照、重建剧集表。
- 每一条删的都带 `undo: [{ path, rev }]`（季连字幕、海报一起）。后台存着，点「撤销」就交给 `POST /api/admin/lib/restore { files: [{ path, rev }] }`：
  一次最多 500 个，那儿已经有文件的不盖，回 `{ restored, there, failed }`；没还完再叫一次。后台不会再自动删还原过的。

**只列出来那一轮**

- `dry: true` 照样全部核对一遍，只回 `would`（会删的），一个都不删；再带 `undo: 1` 就连还原清单一起回。后台每次真删之前都先这样问一遍。
- 后台第一次打开、清单换了来源、新认了一个报片库的账户，头一轮都只列出来，下一轮才删。清单在后台「内容 › 片库体检」。

**接口**：`POST /api/admin/lib/clean`（机密 `OS_ADMIN_TOKEN`）

- 收 `{ movies: [{ keep, drop: [路径…] }], seasons: [季的路径…], dups: [{ keep, drop: [季的路径…] }], dry?, undo?, deadlineMs? }`。
- 回 `{ ver, guard: 2, dry, deleted, held, gone, failed, would? }`。后台看到 `guard: 2` 才真删；`gone` = 片库里已经没了。
- `held` 里带什么时候再看：`final` = 文件名里就定了的，留的那份没换就不用再看；`month` = 一个月；`later` = 这一次没轮到；都没有 = 一天。
- 核对到 45 秒就收（`deadlineMs` 能改，最多 60 秒）。电影最多 4 对一起核对。量过的片长按 路径 + 大小 + `rev` 存在 R2 `clean/runtime-v1.json`。
- 测试：`node tests/clean.mjs`（260 项，内存里的 Dropbox 替身）。改名字的规则时，后台 `libreport.js` 的 `lclNames` 也要跟着看一眼，两边都要过才删。

每天一次的重复影片巡检（`DUPE_*`）是另一套，默认只报告；留哪份也按规格挑。

### v25.31：片库自己出一份清单（`GET /api/admin/lib/report`）

后台的查重、补齐、自动拉片都照这份清单来，不用等手机打开 App 上报。只读，机密 `OS_ADMIN_TOKEN`。

- 字段和 App 的上报（`ios/Cuven/Core/LibraryReport.swift`）一样：`movies`（TMDB 编号）、`dups`（同一部有几份的，`shown` 是 App 显示的那份）、`shows`（每一季在哪个目录、有几集、目录名写着几集）；
  另外有 `source: 'worker'`、清单的时间 `at` / `tvAt`，没认出来的有几个（`hidden`、`unmatchedShows`）。
- 文件名 → 编号存在 R2 `lib-ids-v1.json`，一次最多新认 240 个。没认完只回 `pending`（还剩几个），不报半份，接着问就接着认。
- 片库锁着回 423；没配 `TMDB_API_KEY`、片库还没列好回 503。
- 测试：`node tests/lib-report.mjs`。

### v25.25：内容语言（`lang=en`）

用户（2026-12-21）：「服务器给的内容也英文化」。App 英文界面要英文的简介、演职员、分集名、人物页、字标和海报。

- `/api/tmdb`、`/api/tmdb/season`、`/api/tmdb/person` 带 `?lang=en`，`/api/tmdb-batch` 的请求体带 `lang: 'en'`。只认 `en`（`en-US` 也算）。
  **不带、或者别的值，都是原来那套中文**：回包、缓存键、问 TMDB 的地址一个字不变（网页版、Windows 版、旧版 App 不受影响；
  改之前和改之后拿同一批请求对过，回包和问 TMDB 的每一下都一样）。
- 英文那一份 = 中文的简要结果 + 按它的编号再问一遍英文：
  - 先拿中文的简要结果（和不带 `lang` 的请求同一个缓存、同一个取法）。认的是哪一部、`title`（中文名）、年份、`genres`（中文类型名）都以它为准：
    两种语言认的一定是同一部；App 拿 `title` 当键的地方（看过的记录、一起看、请求）换了语言也对得上。
  - 再按编号问英文：`en`（英文片名）、`overview`（没有英文简介的留中文）、海报；全量再加英文的演职员、字标（英文的先）、剧照。
    电影的 Apple TV 图只查美区。
  - 回包带 `lang: 'en'`（批接口另带 `__lang: 'en'`）。老版本的 Worker 不认这个参数，照旧回中文、没有这个记号——App 靠它知道片库认不认 `lang`。
- 分集（`/api/tmdb/season`）：集名、简介先要英文的，英文简介缺的那几集补中文。人物（`/api/tmdb/person`）：名字、作品要英文的，生平没有英文的回落中文。
- 英文那一份另存缓存（键多一个 `l=en`），寿命和中文的一样；批接口里它另算预算（简要多 1 次、全量多 3 次 TMDB），预算用完的名字这次不回、下次再问。
- 测试：`node tests/lang.mjs`（40 项，不用样片）。

### v25.35：`/auto` 从传输送达的那个 Dropbox 读

用户（2026-12-22）：「因为我更新了 dropbox 账号 现在 auto 文件夹应该在另一个」「你直接叫片库读传输到达的那个账户的 auto」。
传输（请求添加的下载落点）用的 Dropbox 可以和片库自己的不是同一个。以前片库只看自己的号，传输一换号，新传完的片子就再也不出现。

- **怎么接上**：后台每 10 分钟那一轮看传输送到哪个号；和片库读的不一样，就叫传输把那个号的授权**直接**交给片库
  （Worker → Worker，`POST /api/admin/lib/accounts`，带 `auto: true`；后台、日志、回包里都看不到）。传输以后再换号，同样再交一次，片库自己跟过去，不用人设。
  交过来时先真的列一次 `/auto`、取一次播放链接，缺权限、授权不对就 400 说清楚缺什么，什么都不改。成功的那一刻就重列 `/auto`，不等下一轮。
- **读哪几个号**：现在送达的那个排最前，以前送达过的（最多 4 个，`autoOld`）和片库自己的号里的 `/auto` 照样读——换号不会让已经传完的片子从 App 里消失。
  同一个路径几个号里都有，算排在前面的。电影、剧集的文件夹（`/ram`、`/ram2`……）还是只在片库自己的号里。
- **动手之前先找在哪个号里**：播放、外挂字幕、体检、清理、还原，凡是 `/auto` 里的，先问清楚文件在哪个号再动；别的号里同名的不碰。
  有个号一时连不上时，不会把它里面的片子说成「挪走了」，片单先用上一份；以前那个号的授权没了，只少它里面的，不挡着新片。
- **团队的号**：整个 Business 团队的令牌要说清楚以哪位成员的身份（`Dropbox-API-Select-User`），记的是传输写进的那个人；没给就用授权的那位管理员。
- `GET accounts` 多了 `autoFrom`（`/auto` 现在从哪个号读）、`auto`（`{id, label, folder, broken}`；就是片库自己的号时是 `null`）、`autoOld`；
  `POST accounts/auto {id}` 手动指（空 = 片库自己的号）；`GET space` 几个号各用了多少。健康页有一行「传输送达的 Dropbox」（只写连不连得上，不写是谁的）。
- 凭据和换号用的一样，AES-GCM 加密存在 `lib-accounts.json`。那份文件一时读不出来时接着用手里的，手里也没有就先不重列（以前会当成「没设过」，去列另一个号）。
- 没交过授权的部署和 v25.34 一模一样。测试：`node tests/auto-acct.mjs`（59 项）。
- **v25.36**（独立复核查出、同一天补上）：整个团队的令牌认得出来了（Dropbox 的原话前面带着接口名，以前只看前 100 个字，正好切掉了要认的那几个字）；
  存号的那份读不出来、写不进去就报错，不再当成「一个号都没有」写回去（改之前那一份另存 `lib-accounts.prev.json`）；
  删 `/auto` 里的，哪个号没答上来就不删；以前送达过的号被停了、授权没了，不挡着新片和还原；片子从 `/auto` 挪走以后，老路径照 id 放得出来。
- **v25.50**：接着看开得更快。App 要主列表时带上 `?t=秒`，主列表写一行 `EXT-X-START`，播放器直接从断点那一段读起；以前它先把开头几段下一遍才算准备好，再跳到断点，
  片子大、网慢时白等好几秒。主列表一到先取进边缘缓存的，也换成断点那一段。不带 `t` 的（老版本 App、网页版）回的和以前逐字节一样。
- **v25.49**：App「Cuven Smart Library」里的影片也有在线字幕。文件在用户自己那边，这边读不到：App 报 TMDB / IMDb 编号、季和集、文件指纹、片长、帧率、片源种类，
  这边照原来那一套去找、挑、下载、清洗、认繁简、记调用。`GET /api/subs/ext` 是有哪几条（`warm=1` 只查目录，不花下载额度），`/api/subs/ext/vtt` 是整份 WebVTT；
  POST 上来这个文件自己的字幕每句的时刻（没有字）就拿它对齐，当场算、不存。文件的那份目录还没查好时，先照着按编号查的那份列。不收服务器地址、文件名、片名，调用记录里写的是编号。
  测试：`node tests/subs-ext.mjs`（52 项）。
- **v25.48**：片子自带的图形字幕转文字，有几部总差几段、永远做不完（《真人快打2》《龙猫》《帕丁顿熊2》……，一天半里失败 1386 次，手机每次打开都重来）：
  读一段要开几十上百条连接，平台一个请求同时只让开 6 条，排着队的过了 400 毫秒没回头就被当成「慢」各补一发，回源次数翻倍、超过 180 次的上限，整段报错。
  现在一次最多同时读 5 段、不补发；按打算开几条连接切，读满 8 秒就先交，读不完的从 `upto` 接着要；中间有一处读不出来，前面读到的照给。
- **v25.47**：《猛禽小队和哈莉·奎茵》（原盘那一份）认成了 TMDB 上一条没有日期、没有海报的同名条目，App 不显示没有海报的，一直看不到；写明是哪一部。
- **v25.46**：62 季剧集的末尾各多出两「集」，其实是种子里带着的广告小片（几百 KB，整个名字就是「【更多…请访问 www.…】」），看完大结局会自动接着放广告：不再算影片。
  目录名认不出是哪一部的剧集，改看里面的文件名（前 6 集里至少两集写着同一个片名、和 TMDB 几乎一样才认）：清洗后只剩「Ⅱ.1080p…」「Re.1080p…」的几季以前在 App 里看不到。
  还认不出的写进片库自己的报告（`lost`），后台列出来。《骸骨骑士大人异世界冒险中》标着第 1 季、下来的是第 2 季的，照文件归位。
- **v25.45**：后台自动删掉多出来的那份以后，在那份上看到一半的「继续观看」就断了（App 和网页版记的是文件的位置）。删的时候记进挪动表（旧的 → 留下的那一份的同一集），App 每次取片库照这张表接过去，各个版本都算。
- **v25.44**：《痴迷》有两份一模一样的文件，带追踪码的认对了，不带的认成了同名的另一部（2025），App 里多出一部放错片子的；两份都认成《痴迷》，多出来的那份后台自己会删。
- **v25.43**：《电锯人》在 TMDB 上没有中文名，改对以后 App 上成了「Chainsaw Man」、搜「电锯人」找不到，写明中文名。
- **v25.42**：照片长（文件的和 TMDB 的）、集数把请求来的片子全对了一遍，又有 5 部要的和下来的不是同一部，照真的那一部认：《电锯人》第 1 季标成了「总集篇」，真人版《凡人修仙传》标成了动画，《龙之家族》第 3 季标成了幕后特辑。
- **v25.41**：片库里有、App 里却看不到的 13 部电影和 8 季剧集认出来了（TMDB 上认不出的，App 不显示）。文件名写成「原名 AKA 英文名」的两个名字都搜；年份写了两遍、片名和规格词同名（《Opus》）、导演剪辑版、「某某 1」也认得。文件名帮不上忙的，照文件核对过片长和音轨以后写在 `NAME_FIX` 里。App（build 961 起）每 7 天在后台把资料核对一遍，改认过的才会换过来。
- **v25.40**：以前下错的 5 部照真的那一部认。论坛的帖子挂错了种子，要的是一部、下来的是另一部：点《末世行者》放出来的是《白雪公主》，标着《古战场传奇》第 2 季的其实是《师兄啊师兄》169 集。文件都是好的，不改名、不删；当初要的那 5 部算没有，能重新请求。对照表在 `AUTO_TAG_FIX`；请求添加 3.5.14 起传之前就认得出来，不会再有新的。
- **v25.39**：在线字幕登录被拒过一次、后来登上了的，自检页不再过了几个小时还写「被拒」。以前后台会照着发信，叫人去改 OpenSubtitles 的密码。
- **v25.38**：网页「即将加入 › 加入时邮件提醒我」又存得下了。v25.34 收紧编号时漏了网页发的 `np-<TMDB 编号>`，全被拒收。
  点进额外电影文件夹（`/ram-pack1`）下面的文件夹也又列得出来了：App 和网页发的是切掉 `/ram` 剩下的 `-pack1/…`，v25.34 起一律 404。
  自动清理：留下的那份只在以前送达过的 Dropbox 里、要删的在片库自己的号里，就不删（`cleanOldHome`）：那个号的授权哪天没了，留下的那份放不了，片子就彻底没了。留在现在送达的那个号里的、两份都在同一个号里的照旧。
- **v25.37**：Dropbox 换令牌那边一时出错（5xx、限流）回 503「过几分钟再试」，不再说成授权坏了。
  自检页（`/health`）真的去问一次 TMDB 的钥匙还认不认（一小时一次），不认了那一行打 ⚠️，后台据此提醒。

### v25.20：片库可以换 Dropbox 号（和传输面板「添加 Dropbox」一样）

用户：「允许切换 dropbox 账号，以获取电影和电视剧文件夹，参考（传输）」。在 security.cuven.us「片库」页的「Dropbox 账号」里加号、换号。

- 加号：自己的 Dropbox App 的 App Key / Secret，打开授权链接（`token_access_type=offline`）登录要加的号，把授权码贴回来；片库 Worker 换成 refresh token、认出是哪个号。
  App Secret 和 refresh token 用 AES-GCM 加密存 R2（`lib-accounts.json`；钥匙从机密 `LIB_ACCOUNT_KEY` 派生，没有就用 `OS_ADMIN_TOKEN`，换了机密要重新加号），回包和控制台都不带。
- 换号：挑那个号的电影主文件夹、额外的电影文件夹、剧集文件夹（先在那个号里看在不在；剧集文件夹不在照换、提醒一句）。片库改用这个号的令牌列目录、取临时链接。
  每个号各存一份文件夹（`lib-roots.json` 的 `byAccount`）；Worker 变量（`DROPBOX_*`、`ROOT_FOLDER`、`TV_FOLDER`）那个号叫 `env`，随时换回。快照记着是哪个号列的，换了就整库重列。
- 锁着时换号：片库照锁定时的样子；解锁时照新号整理，按内容指纹（`content_hash`）认出搬到新号的片子——「继续观看」、上新时间、在线字幕跟过去。
- 解锁前先看一眼：电影或剧集的文件比锁定时少一大半（文件夹挪走了、改名了、搬到别的号了）先不解锁（409，说清楚少了什么），确认了再「仍然解锁」。
- 后台接口（都要 `OS_ADMIN_TOKEN`）：`GET/POST /api/admin/lib/accounts`、`POST accounts/use`、`POST accounts/remove`、`GET dirs?acct=`、`GET account`。

### v25.19：电影可以放在好几个文件夹里

用户：「有部分电影文件被我移动至新文件夹 ram-pack1，你添加一下后端路径并且允许我后续扩展其他路径」。在「片库」页的「电影文件夹」里加减。

- 电影 = 主文件夹（`ROOT_FOLDER`，或者这个号设的）+ 后台加的额外文件夹；每个文件夹各自递归列、各自一个增量游标（快照 `_cursors`），文件夹换了下一次预热整库重列。
  加之前先看 Dropbox 里有没有（没有就搜同名的告诉你在哪）；不能是整个 Dropbox，不能和主文件夹、剧集文件夹、/auto、彼此里外重叠。列不到的额外文件夹当它是空的（快照 `missing`），片库照常。
- App 不用改：`/api/all` 每部片按它自己那个文件夹算深度，回包多一个 `roots`；`/api/list` 收到额外文件夹里的绝对路径就直接列，根目录那一页把额外的文件夹也列出来。
- 片库锁定：记文件 id、解锁认挪动都算上额外的文件夹；按 id 找不到的（换了 id 的）再按内容指纹、同名同大小认一遍（两边都只有一个才算）。
- 测试：`node tests/lib-lock.mjs`（69 项：锁定 / 解锁、多个文件夹、解锁前的检查、加号 / 换号 / 换回 / 删号）。

### v25.18：片库锁定——整理 Dropbox 的 /ram 时，App 里的片库不跟着乱

用户：「加一个数据库锁定功能 因为我要调整 dropbox 的 ram 文件夹」。在 security.cuven.us「片库」页锁定、解锁。

- 锁着的时候：片库本体（`ROOT_FOLDER` 的电影、`TV_FOLDER` 的剧集）照锁定那一刻的样子给 App——webhook、cron、过期刷新、冷启动回源、
  手动刷新、剧集表重扫都不再重列这两个目录；/auto 那一层照常（新传进来的照样上架、请求添加照样就绪）；大图、精选照常维护。
- 不删文件：每日查重巡检跳过，`/api/dupes/prune` 回 423。
- 锁定那一刻先把片库对到这一刻，再记下每个视频文件的 Dropbox id（R2 `lib-lock/ids.json`）：锁着时被挪走、改名的片子，
  取临时链接时路径找不到就按 id 再取一次，照样能播（解锁以后这份还留着，拿着旧路径的 App 也播得了）。
- 解锁：先按 id 认出每个文件挪去了哪儿，再整库重新对一遍——挪过的片子「上新时间」用原来的（只往早里改）；
  在线字幕的记录（键 = sha1(路径|content_hash)）跟着挪到新路径的键下（后台分批，cron 接着做，新键下已有的不盖）；
  挪动表留 90 天（`GET /api/lib/moves` → `[[旧路径, 新路径], …]`，A→B 以后又 B→C 的，A 也指向 C），App 和网页版按它把「继续观看」「稍后再看」接到新路径。
  图形字幕认字的记录按内容指纹存，本来就不受影响。
- 后台接口 `/api/admin/lib/*`（和 `/api/admin/os/*` 同一个机密 `OS_ADMIN_TOKEN`）：`state`、`lock`（`{ by, note }`）、`unlock`、`moves`。
- 测试：`node tests/lib-lock.mjs`（25 项：内存里的 Dropbox 替身，锁定、整理、解锁、再整理一次）。

### v25.17：OpenSubtitles 上所有语言的字幕、增强搜索、后台看得到每一次调用

用户：「应提供 OpenSubtitles api 获取的所有语言字幕，编写增强型 OpenSubtitles 搜索，并在后台让我可以查看调用和信息以供诊断和定位」。

- 目录：打开详情页时在后台查一遍这部片在 OpenSubtitles 上的所有语言（不限语言、最多翻 4 页），按语言分组，每种语言留 3 条候选，存 R2（`opensubs/cat/v1/`），7 天再查。搜索不花下载配额。
- 增强搜索（在线那条和目录共用）：文件哈希 + TMDB 编号一起查；按编号一条都没搜到（或者认不出编号）再按片名查（文件名里的、TMDB 英文名、原名，搜到就停）；同一条字幕只留一份，哈希命中的优先。
- 主列表：片子自带和在线那条没有的语言，每种一条「法语-(智能)」（`ol-<语言>`），有人选了才下载（1 次配额），存 R2、所有设备共用，对齐和在线那条一样。下载额度快用完（剩 ≤ 5 次）不再为别的语言下载、只列下载好的；在线那条不是中文、片子自带已经有同一种语言时不再重复列（系统菜单只按语言起名字），改成默认打开自带的那条。
- 调用记录：每次操作的每个请求（方法、路径参数、状态码、耗时、条数、剩余下载次数、出错原因）写进 R2（`oslog/v1/`，桶的生命周期规则 30 天自动删），不记 API Key、账号、密码、token、下载链接。
- 后台诊断接口 `/api/admin/os/*`（`Authorization: Bearer <OS_ADMIN_TOKEN>`；没配就 404）：`status`、`log`（筛出错 / 操作 / 片名）、`log/item`、`file?path=`（在线那条、目录、各语言下载过没有）、`file/refresh`（重新查）、`search`（手动搜，只搜不下载）。security.cuven.us「在线字幕」页用它。
- 测试：`node tests/os-cat.mjs`（29 项）。

### v25.16：图形字幕里粤语的那几条标成 yue-Hans / yue-Hant

系统的字幕菜单（iOS 26）只按 `LANGUAGE` 显示名字、不显示 `NAME`（「英文-(智能)」显示成「英语」），同一种文字的粤语、国语两条会都叫「简体中文」。
主列表里粤语的那条标成 `yue-Hans` / `yue-Hant`（菜单里是「粤语（简体）」「粤语（繁体）」），默认打开哪条照旧；`pgs.json` 里给 App 认字用的 `lang` 不变。

### v25.15：内嵌的图形字幕（PGS）不再丢掉

用户：「影片如果本身有携带字幕或内嵌字幕不用丢了」。蓝光原盘带的字幕是图（PGS），HLS 只认文字字幕，以前一律不列。

- 索引（`HLS_IDX_V` 3）记下每条 PGS 轨每个显示集在文件里的位置（Cues 里就有），不多读一个字节。
- `/hls/<签名>/pgs.json`：列出图形字幕轨；`?tracks=&t0=&t1=` 按时间段一次给几条轨（同一时刻的字幕块在同一个簇里挨着，一个簇读一次），
  服务器解出每一句、画成黑字白底的 1 位 PNG（几百字节到一两 KB）；`POST ?track=` 收 App 认出来的字（条数要对，先到先得），存 R2。
- App（`PGSText`）在本机用 Vision 认字（不是翻译，是片子自带的字幕），打开详情页、开始播放时在后台做；认好的轨道进主列表（`g<轨号>`），
  名字按轨道名（「简体中文（粤语）」），和内封文字字幕一样排：没有别的中文时简体中文默认打开。
- v25.13 的本机翻译撤回（用户要求电影字幕不翻译）；v25.14：只找到英文的片子每 3 天再去 OpenSubtitles 找一次中文。

### v25.11：影片字幕只用内封的和 API 拉的（已被 v25.12 取代）

用户要求「影片字幕只允许从api拉取或内嵌」：

- 同目录的外挂字幕文件（`.srt / .ass / .ssa / .vtt`）不再列出：HLS 主列表、`info.json`、`/api/subs` 里都没有它们，
  `/api/subs/vtt` 也不再转换外挂文件（回 404；OpenSubtitles 那条 `os=1` 照旧）。不再为找外挂字幕去列 Dropbox 目录。
- 网页播放器（首页弹窗与独立页）拿掉「挂载本地字幕」。
- 留下的：片子内封的文字字幕、OpenSubtitles API 找来的那条（App 里叫「智能字幕」）。没有内封中文的片子，在线那条默认打开。
  在线那条的自动对齐照旧先用内封字幕，再不行用 OpenSubtitles 上同哈希的字幕当参照（不再拿外挂文件当参照）。
- 开关在代码里：`SIDECAR_SUBS`（`false`）。v25.12 去掉了这个开关，外挂字幕回来当备用（见上一节）。

### v25.10：视频轨被停用的 MP4

《菜单》补齐参数集（v25.9）以后还是只有声音、画面是 QuickTime 图标：它的视频轨 `tkhd` 标志是 `0`（没启用、不在影片里），
苹果的播放器跳过停用的轨道，只放音轨。

- 片子里一条启用的视频轨都没有时，把第一条视频轨的 `tkhd` 标志改成「启用 + 在影片里」（`0x000003`；只改标志字节，文件大小不变）。
  有启用的视频轨就不动（杜比视界双轨片的增强层、备用角度本来就该关着）。
- 和参数集补齐走同一条路（下面 v25.9 那一节）：判断版本 1 → 2，R2 里的旧判断作废、每个文件重判一次；ETag 后缀变成 `-ps2`。
  只需要改标志的片子 Δ = 0，moov 也从内存出，所以在内存里的 moov 上补做 v24 的改名（`hev1` → `hvc1`、带杜比视界配置盒的 → `dvh1`）。

### v25.9：参数集只在码流里的 HEVC / 杜比视界 MP4

有的 MP4（Disney+ WEB-DL 的杜比视界 P5，例：《菜单》）样本入口是 `hev1` / `dvhe`，`hvcC` 里一个参数集都没有，VPS / SPS / PPS 只在每个关键帧里。
苹果的解码器只认 `hvcC` 里的参数集，iPhone 上只有声音、画面是 QuickTime 图标；v24 的热修补只改名，改了名也播不了，所以原样放过。

- 带 `?safari=1` 的 MP4 / MOV 第一次被请求时读文件头 64KB 判断；要补时再读整个 moov 和第一帧的开头，把第一帧里的参数集抄进 `hvcC`，
  改名 `hvc1` / `dvh1`（规则同 v24）。moov 变长 Δ 字节，后面的字节整体后移 Δ，`stco` / `co64` / `saio` 里的偏移跟着加 Δ。
- 对播放器是一个大了 Δ 字节的文件：ftyp 和新 moov 从内存出，其余字节照旧经 `/stream` 回源（Range 平移 Δ，拖动的并行预读、对冲、续传都在）。ETag 带 `-ps1`。
- 判断结果按「路径 + content_hash」记进 R2（`mp4-psfix/v1/…`，不需要补的也记），之后只查内存 / R2。分片 MP4、moov 超过 24MB、第一帧里找不齐参数集的不碰。
- 变量 `MP4_PSFIX=0` 关掉。

倒影光的关键帧（`/hls/<签名>/still.mp4?t=秒`，和主列表同一个签名、同一个 `dv` 参数）：App 的倒影光不能在正在放的 HDR / 杜比视界 item 上取帧
（接上视频输出，屏上的画面就被改坏），所以另取一路。Worker 从边缘缓存里取出播放器正在放的那一段，找 t 之前最近的视频关键帧，
做成只有这一帧的小 MP4（init + 一个分片，响应头 `X-Still-Time` 是那一帧的时刻）；App 用 AVAssetImageGenerator 按 SDR 解成小图打光。
只读缓存里现成的段，不回源 Dropbox：没有就 404（App 照旧用剧照）。直链的 MP4 / MOV 不经这里，App 直接对同一个地址取关键帧。
`still.mp4` 是只有一帧的普通 MP4（不分片、时长写实），支持 Range（AVFoundation 先用 `bytes=0-1` 探一下，回整份 200 它会拒收）。

**cuven.online 区域的缓存规则**（2026-12-17 加）：stream / edge1 / edge2 上的 `/stream…`、`/hls/…` 不走 CDN 缓存（Bypass cache）。
网址结尾是 `.mp4` 的请求 Cloudflare 当成可缓存的文件，冷缓存时会去掉播放器的 `Range`、向 Worker 要整份文件
（真机上《菜单》续播到 31% 时「播放失败」：13GB 从头发，播放器跳不过去）；Worker 自己有缓存（Cache API 不受这条规则影响），
所以这两个路径不需要 CDN 缓存。规则在 Cloudflare 控制台 › cuven.online › Caching › Cache Rules，删掉即恢复原样。

### v25.8 / v25.8.1：播放稳定性

用户反馈：网不好时常常播着播着断掉，有时要清缓存、重开才能再播一阵。这一版改的是 Worker 这一边（App 那一边见上面「播放稳定性」）：

- 共享的进行中请求（临时链接、令牌、HLS 索引、字幕目录的 singleFlight）有了寿命。领头的活挂在 `waitUntil` 上，发起的请求断开也照样做完；
  跟着等的最多等几秒，等不到就自己做。以前领头的请求一断，同一个实例里这部片后面的请求会一直挂着，只能换节点或等实例回收。
- 分段请求不再干等后台预取。v25.8.1 起按吞吐取舍：从那一路收到第一个字节起量速度，它在动、估计比重新读快，就接着等
  （计划最多 8 秒，快写完的可以略过，绝对上限 9 秒）。1.5 秒没有新字节、起步 1.5 秒没有首字节、或者要等过 8 秒，才另起直读。
  「预取没赶上」只记真停住、失败或比实时还慢的：播放器来得早不算。这部片的预取超时或比实时还慢，5 分钟内不再预取。
- Dropbox 临时链接 2.5 小时后在后台换新，换不成接着用还没过期的；Dropbox 回 401 就换令牌重试一次；
  文件被挪走、改名时按记下的文件 id 再取，还找不到回 404 `{ error: 'moved' }`。
- 字幕分段永不回 404 / 502：出错、超时（8 秒）回空 VTT（200、no-store），不让播放器停下；同目录字幕的目录列表缓存 10 分钟。
- 分段回源的重连预算按这一段的切片数给（`HLS_OPEN_MAX` 可改），静默 8 秒就重连（`HLS_STALL_MS`，以前 20 秒）。
- 转码音轨：调转码 Worker 15 秒超时、失败重试一次、校验回包；有解码错误或帧数对不上的照出，但不进缓存。
- 建索引时的瞬时错误（401 / 403 / 404 / 408 / 409 / 410 / 425 / 429）不再当成「格式不支持」缓存一天。
- 片库不收同步、下载到一半的临时文件（`.syncthing.*`、`~syncthing~*`，以及其他以「.」「~」开头的文件）：它们不完整，点开必然播不了。

### 优选入口与运行时配置（v19 起、v25.7）

- **入口不止一个**：`EDGE_HOSTS` 填绑到这个 Worker 的其他主机名（逗号分隔，可带 2053 / 8443 这类端口）。`/api/edge` 回当前入口和全部入口，
  `/api/edge/ping?b=<字节>` 是测速负载（随机字节，最多 4 MB）。签名只盖路径，所以同一条地址换哪个入口都有效；开了 `AUTH_SECRET` 时，
  跨入口的探针也用同一枚签名。网页版在空闲时实测各入口，6 小时测一次；iOS 由 Cuven Pass Pro 自动优选。
- **现在的部署**：`EDGE_HOSTS = edge1.cuven.online,edge2.cuven.online`。Cloudflare 托管 DNS 的域名不能直接灰云 CNAME 到优选域名，
  所以用 Cloudflare for SaaS：每个 `edgeN.cuven.online` 是一个自定义主机名，灰云 CNAME 到一个优选域名，再加一条 Worker 路由。
  `cuven.us` 下的主机名被 Cloudflare for SaaS 拒绝，所以放在 `cuven.online` 下。细节见 [docs/ios-design.md](docs/ios-design.md)「播放 › 线路」的「部署侧」。
  要加新入口：照样加一个 `edgeN.cuven.online`，再写进 `EDGE_HOSTS`（或者经下面的运行时配置下发 `pass.edges`）。
- **`/api/app/runtime`**（v25.7）：App「获取软件更新」取的配置，没设就回代码里的默认那份：

  ```json
  { "version": 1,
    "pass": { "nodes": ["pass.cuven.us"] },
    "compat": { "maxHevcLevel": 153, "maxDvLevel": 7, "maxWidth": 1920, "maxBandwidth": 40000000, "maxFrameRate": 60 } }
  ```

  要改就在 Worker 变量 `APP_RUNTIME` 里放一整段 JSON（`version` 必须是 ≥ 1 的整数，改了内容就加 1），不用改代码、不用重新部署。
  `pass.nodes` 是加速节点（VPS），`pass.edges` 是额外的 Cloudflare 入口。App 只认 cuven.us / cuven.online 下的主机名，
  `compat` 还会再按安全范围收住。变量写坏了照旧回默认那份。回包带 5 分钟的缓存（`max-age=300`）。

### 传到 /auto 就能播放（v25.1–v25.5，`AUTO_FOLDER`，默认 `/auto`）

用户要求：在 auto 文件夹时就立即可用。请求添加把影片传进 Dropbox 的 `/auto`（剧集传进 `/auto/ram2`），以前要等工作人员挪进 `/ram`（电影）/ `/ram2`（剧集）
片库才看得到；现在片库把 `/auto` 当成「待归档」的一层叠上去：

| `/auto` 里 | 算成 | 进哪个接口 |
| --- | --- | --- |
| 名字带追踪码 `[auto-m…]` 的文件或文件夹 | 电影（文件夹里有好几个文件也取最大的那个正片） | `/api/all` |
| 名字带追踪码 `[auto-tv…]` 的文件夹（散放的 `[auto-tv…]` 文件哪边都不算） | 剧集的一季（只有一集也算） | `/api/tv`、`/api/tv/episodes` |
| `/auto/ram2`（`AUTO_TV_SUB`，v25.4）下面的每个子文件夹 | 剧集的一季（追踪码说是电影的照追踪码） | `/api/tv`、`/api/tv/episodes` |
| 没有追踪码、直接放着的视频 | 电影（样片、像单集的 `S01E01` 不算） | `/api/all` |
| 没有追踪码、只装着一个视频的文件夹（文件名没有集号、文件夹名没有季号） | 电影 | `/api/all` |
| 没有追踪码、装着好几个视频、文件名有集号、或者文件夹名有季号（`S02` / `Season 2` / `第二季` / `全 10 集`）的一级文件夹 | 剧集的一季 | `/api/tv`、`/api/tv/episodes` |

- 这一层单独存在快照的 `auto` 字段里，不混进片库本体：增量游标、**重复影片巡检（会删文件）**、首页大图 / 精选都只看本体，碰不到 `/auto`。
  `/api/all` 和库指纹 `g` 才把它算进来，所以这一层一变，`/api/all` 的缓存键跟着翻。
- 每次预热（cron / webhook）重列一次 `/auto`；剧集表重扫时一起收。`/auto` 那一层没变就不写快照、不翻指针，剧集表内容没变就不重写 R2。
- `POST /api/auto/sync?item=<名字>&item=…[&tv=1]`：马上重列 `/auto`、换掉快照里那一层（`tv=1` 时连剧集表一起重扫，TMDB 编号最多等 3.5 秒），
  回 `{ has: { 名字: 收录了没有 } }`；剧集在 `/auto/ram2` 里的，名字是那一季的文件夹名（写成 `ram2/<名字>` 也认）。回包里的 `tvSub` 告诉请求添加
  这边认不认 `/auto/ram2`。剧集要认出 TMDB 编号才算收录（App 靠它对上详情页）。一次最多问 100 个。
- `/api/auto/sync?code=13&code=14`：回 `where: { "13": { path, auto, kind, ready } }`，在 `/auto` 里、已经挪进片库，都回现在的位置。
  `?tmdb=m550&tmdb=tv1399s2`：回 `found: { m550: { path, auto, kind, ready, code } }`，片库里带这个 TMDB 编号追踪码的那一部（片库里的优先）。
  只问 `code=` / `tmdb=` 的不列 Dropbox，查快照（两分钟内核对过就直接查表）。
- 门：这个接口不走 Cookie 门，只收 POST（405）。配了 `AUTO_SYNC_KEY`：带了 `x-sync-key` 就必须对（403）；没带的（App 的「立即播放」兜底）
  有登录 Cookie 照常，没有的只走便宜的那条路（30 秒内最多真列一次，剧集目录不在前台重扫）。带对口令或没配口令：10 秒内最多真列一次。
- Dropbox 慢、限流、出错时回上一次的回答（200 + `stale: 1`），一次都没答过才 503 + `Retry-After`；列目录只重试一次、8 秒超时。
- 工作人员挪走以后，`/auto` 那份从这一层消失，本体的增量把新位置加进来。`/auto` 已经在 `ROOT_FOLDER`（`TV_FOLDER`）里面的，本体就扫得到，不重复叠。
- v25.35 起 `/auto` 可以在另一个 Dropbox 里（传输送达的那个），见「v25.35：`/auto` 从传输送达的那个 Dropbox 读」。
- `AUTO_FOLDER=off` 关掉；健康页（`/health`）有一行「/auto（传完就能播放）」写这一层有几部、多久前列过、剧集那一层在哪儿。

**追踪码（v25.2、v25.3）**：请求添加传进来的电影文件 / 剧集文件夹名字里带着 `[auto-m550-r13]` / `[auto-tv1399s2-r14]`
（`m` / `tv` + TMDB 编号、剧集带季，`r` + 请求编号）。工作人员挪进 `/ram` / `/ram2` 时名字不变，追踪码就跟着走：
- `/api/tmdb-batch` 遇到带追踪码的文件名直接按 TMDB 编号取，不靠文件名猜；剧集表里那一季的 TMDB 编号当场就有，中文名 / 年份 / 集数也按编号取。
- 在线字幕查 TMDB 编号也先看追踪码（文件名或所在文件夹的；剧集要认得出第几集才用）。
- 追踪码不算进片名、年份、季（`r` 前缀免得 `r2001` 被当成年份）。App 按它把「继续观看」和片单接到挪过以后的新路径。
- 追踪码写的是当初要的那一部，不一定是下来的那一部：论坛的帖子挂错过种子，有 12 部要的和下来的不是同一部。这几部片库照真的那一部认
  （`Stream_v25.js` 的 `AUTO_TAG_FIX`，文件不改名），App 也一样：追踪码和片库说的不一样时听片库的，当初那条请求算没成，能重新请求（IPA 963 起）。

### 剧集（`TV_FOLDER`，默认 `/ram2`）

网页版和 App 的剧集都读这几个接口：

| 接口 | 说明 |
| --- | --- |
| `/api/tv` | 剧集表。一级目录 = 一部剧的一季；目录里再分 `Season 1 / S02 / 第三季` 的各算一季；一个目录混着几季文件时按文件里的季号拆开。目录名里读出中英文名、季、年份、分辨率、HDR / 杜比视界、编码、片源、音频、语言、平台、全 N 集 |
| `/api/tv/episodes?path=` | 分集表：按集号排（S01E02 / 1x02 / E02 / EP02 / 第2集 / 第十集 / [02] / 纯数字），样片、预告、花絮、特别篇不算，同一集留大的那个文件 |
| `/api/tmdb/season?id=&season=` | TMDB 一季的分集：中文集名、简介（中文缺的补英文）、剧照、时长；`&lang=en` 反过来（英文的先，缺的补中文） |
| `/api/tmdb/person?id=` | 演员个人页（`&lang=en` 要英文的名字、生平、作品名）：简介（中文缺的补英文）、出生、出生地、部门、照片，和全部作品的编号 / 类型 / 片名 / 角色 / 日期（App 拿编号和片库对，列出库中作品）；边缘缓存 7 天 |
| `/api/tmdb?type=tv` | 只搜剧集（同名电影不会顶掉剧集的图）；剧集按「这一季的年份」也能搜到 |

TMDB 补目录名给不了的：中文名（目录只有英文名时）、这一季的首播年份（首页年份行靠它）、TMDB 编号、这一季的集数。
剧集表存在 R2（没绑就放边缘缓存），10 分钟内直接用、过期先给旧的再后台刷新，定时任务也会顺手刷新。

### Apple TV 素材（`POST /api/atv/art`）

iOS App 里每一部电影的图都先用 Apple TV 的官方素材，TMDB 只兜底（片名、简介、类型仍是 TMDB 的中文）。App 把片库里的电影按批问过来
（`{ items: [{ k: 文件路径, t: [英文名, 原名], y: 年份 }] }`，一次最多 120 部），Worker 回每部的素材：

| 字段 | 素材 |
| --- | --- |
| `poster` | 2:3、印着片名的海报（Apple 有才有） |
| `tall` | 竖版全屏的干净画面（约 0.46；App 裁成 2:3 再压官方字标） |
| `wide` | 16:9、带片名排版的横图 |
| `background` | 16:9 的干净背景 |
| `logo` | 片名字标（PNG） |

匹配和首页大图同一套规则：拿英文名在 Apple TV 商店里搜，折叠标点后片名全等、年份差一年以内才算同一部（同名的重制版宁缺毋错配），只认电影。
一次请求最多新查 6 部（每部一两次搜索加一次详情），其余回 `pending`，App 隔一秒再问；结果存成 R2 里的一份全局索引（`atv-art-v1.json`，
存模板，尺寸按每次请求现场展开），没收录的记下来 7 天后再试，商店接口出错的不记、下次再查。不需要新的绑定或变量；没绑 R2 时索引只在内存里。
老版本的 Worker 没有这个接口时，App 照常用 TMDB 的图。

### 字幕清洗

所有字幕（内封、外挂、OpenSubtitles）输出成 WebVTT 前都过一遍：按行打分，删掉字幕组署名、「××发布 / 出品 / 压制」、
网址、「仅供学习交流 / 禁止商业用途 / 下载后 24 小时内删除」这类声明、QQ 群 / 公众号引流、OpenSubtitles 自己插的广告、
片源文件名；一条字幕删光了就整条不要。片头片尾各 4 分钟门槛低一档；正片中间只删几乎不可能是台词的东西，
「加入我们」「淘宝」「仅供参考」「未经授权」「corrected by the teacher」这类台词不会被误删。ASS 里 Staff / Credit 样式的整条不要，译注留着。

增强型（规则版本 c2）：
- 打分前先把全角折成半角（`ＷＷＷ．ＸＸ．ＣＯＭ` 是专门躲过滤的写法）；ASS 的矢量绘图指令（`{\p1}` 之后的 `m 0 0 l …`）、整行乱码直接删。
- 新认得的：新版 OpenSubtitles 广告（ai.OpenSubtitles、Nord VPN、浏览器插件）、`Resync for … by`、`Subtitles improved by`、
  「本资源来自」「转载请注明」「扫码关注」「更多……请访问」「机翻 / 如有错误欢迎指正」、更多字幕组名。
- 水印：整份字幕在手时（外挂、在线、直连整份），同一行在全片反复出现（≥ 3 条、前后跨 10 分钟或片长两成）、
  自己又带点署名味道（或长得像水印：括号 / 装饰符包着、带 @、像网址）就全片都删；「好的」「Thank you.」这类高频台词不受影响。
- 署名块：片头片尾一条署名被删干净了，前后 12 秒内紧挨着的「鸣谢」「感谢观看」这类弱信号一起删；
  片头片尾挂了 8 秒以上的一条（署名卡）门槛再低一档；开场旁白这类长字幕没有署名信号，留着。
- 像台词的行（你我他、语气词、问号叹号结尾、对白横杠）只靠弱信号时减一分。
- 修了一处误删：HLS 分段原来按「这一段里的前 6 / 后 6 条」认片头片尾，几乎每一段的每一条都按片头的门槛删，
  正片里「这家工作室出品的片子」这种台词会被删掉。现在分段只按时间认；外挂与在线字幕整份洗一次留在内存里，
  每段只取自己那一截（不用每段都把整份读出来重洗）。

规则版本 c3：
- SRT / VTT 里残留的 ASS 写法先收拾掉（ASS 转出来的 SRT、MKV 里的文本字幕轨常见）：`\h` → 空格、`\N` → 换行、
  `{\an8}` 这类标签去掉（顶部的仍然放顶部）、`{\p1}` 画的图形不要。原来只有 ASS 轨处理这些，SRT 里的 `\h` 原样上了屏。
- 一个字一个空格排开的汉字（「翻 译」「时 间 轴」）打分前并回去。整行只有职位、名字在下一行的署名卡
  （「翻 译 / blossomoon　大头小波……」）整条删；名字另起一条、时间一模一样的也删。
  认不出的职位（「海 报」这种排开写的小标题）挨着已经删掉的署名卡才删，台词里强调语气的「不 可 能」留着。
- 没有冒号的职位行（「翻译 张三」）只算弱信号：前后挨着的另一条也是职位行，或者后面跟了一串名字 / 英文 ID 才删；
  单独一句「后期 再说」留着。
- 新认得的广告：推广 / 商务 / 广告合作与「请联系……邮箱」、QQ 号 / 微信号、视频站账号、盗版片源站（电影天堂、YTS……）、
  博彩（「注册送彩金」）、躲过滤的网址（`www 。xx 。com`、`xx点com`）、「严禁商用 / 请勿转载」。
  台词里也会说的只算弱信号，凑到一起才删：邮箱地址、「在线观看」「免费下载」「提取码」「六合彩」「支持正版」。
- 同一条里删了署名 / 广告，剩下带署名味道的行（`@账号`、邮箱、鸣谢）不留。
- 少一处误删：行首的英文署名（`corrected by` / `encoded by` ……）只认一句话的开头，
  上一行没说完接下来的半句（「The essay was / corrected by the teacher.」，跨两条字幕也算）不再被删。

### 健康页

`/health` 不用登录。上半截是基础：Dropbox 令牌、账户（邮箱只露首字母与域名）、片库目录、影片数、R2、快照（几部、多久前、有没有游标）、
库指针、这次请求落在哪个边缘（colo、RTT、协议）、全部入口（`EDGE_HOSTS`）。下半截是可选功能有没有生效：DTS / TrueHD 转码
（绑没绑、在不在线、两边密钥一不一致）、TMDB、OpenSubtitles、剧集目录（扫到几部）、访问保护（`AUTH_SECRET`）、`/auto` 那一层。
缺了 Dropbox 的三个密钥时整页回 503。

### 可选：OpenSubtitles 自动补字幕

每部片都带一条 OpenSubtitles 找来的在线字幕，在播放器的字幕菜单里随时切换：片子自带简体中文（或认作简体的「中文」）时，
默认仍用自带的那条，在线的只作备选（起播也不等它）；没有自带的中文时，在线那条默认打开，全程不用挑。打开详情页时就在后台开始找
（iOS App 与网页一样预热），播放时主列表里就有。找好了的（预热的回包里有在线那一条）iOS App 记在本机（`SubsReady`，30 天、最多 3000 部），
再打开那部片的详情页不再预热——Worker 不用再为它列一次目录、拿一次临时链接；字幕本身存在 Worker 那边（见下），每部片只用一次下载配额。
预告片不选字幕，也就不去拉预告片的字幕。在主 Worker 上配 Secret：

| Secret | 说明 |
| --- | --- |
| `OPENSUBTITLES_API_KEY` | 必填。在 opensubtitles.com 登录后，到「API consumers」里新建一个拿到 |
| `OPENSUBTITLES_USERNAME` / `OPENSUBTITLES_PASSWORD` | 强烈建议。登录后下载配额按账号算（免费账号每天约 20 条，VIP 1000 条）；不登录就按 Workers 共享的出口 IP 算，基本拿不到。**用户名不是邮箱**：OpenSubtitles 的接口只认 opensubtitles.com 的用户名（网站上能用邮箱登录，接口不行；opensubtitles.org 的旧账号也不通用）；只放在 Cloudflare 的 Secret 里，不写进代码 |

可选 `OPENSUBTITLES_DISABLE=1` 关闭。绑了 R2（`FILE_CACHE`）时结果长期存在 R2 里，每部片只用一次下载配额；没绑就放边缘缓存。

**User Access Token 全自动**：配了账号以后，Worker 用它登录换 token（存在进程内和 R2，20 小时内复用、到期自己重新登录）；
token 被对方提前作废（改了密码、在别处登出）时，请求一回 401 就丢掉旧的、自动重新登录一次、换上新 token 再试，不用等它过期。
**登录被拒不反复试**：登录失败记在进程内和 R2 里（按 API Key + 用户名 + 密码的指纹，SHA-256 前 16 位）——账号、密码、API Key 被拒的 15 分钟内、
对方出问题（429、5xx）的 2 分钟内不再去登录，这期间只用 API Key（拿同一组错账号反复去试没有用，OpenSubtitles 还会把反复试错的登录暂时锁住）；
在 Worker 里改了这三项里的任何一项，指纹变了，下一次马上重新登录。用户名前后的空格去掉再登录。

**服务状态** `/api/subs/status`（和别的接口一样走访问保护；iOS App 账户页「播放」里「首选字幕」下面那一行「智能字幕」就是它）：
`state` 是 `ok`（正常）/ `quota`（今天的下载额度用完了）/ `auth`（账号、密码或 API Key 不对）/ `error`（连不上、接口出错）/ `off`（没配），
被拒时 `reason` 说清是哪一项：`login`（用户名或密码；登录被拒以后单独用 API Key 再问一下 `/infos/formats`，通了就是它）/ `key`（API Key），
用户名里有 @ 另报 `emailUser: true`，`osMessage` 是 OpenSubtitles 自己说的原因（去掉了账号、密码、API Key 本身）；登录被限流是 `error` + `reason: rate`。
另有 `account`（用账号还是只有 API Key）、`latency`（毫秒）、`remaining` / `allowed`（今天还能下载几条 / 每天几条）、`resetAt`（额度什么时候恢复）。
配了账号时问 OpenSubtitles 的 `/infos/user`（按账号算的剩余次数），只有 API Key 时问 `/infos/formats` 看通不通；真实下载回报的剩余次数、
额度用完时给的恢复时间也算进来（碰到额度用完当场作废缓存）。结果在边缘缓存 10 分钟，缓存键带同一个指纹（Worker 里改了账号、密码、API Key 就不用旧结果）；
`?fresh=1`（App 里点那一行）不用缓存、也不管登录失败的记录，1 分钟内最多真问一次。
不用登录就能打开的 `/health` 只说「账号登录被拒（HTTP 401）」，不写对方的原因、不提用户名长什么样，也不为这一页去登录。
只回状态和数字，不带账号名、用户编号。

- **默认哪一条**：自带的简体 > 自带的「中文」（抽一段文字认繁简，认作简体的）> 在线的中文 > 自带的繁体 / 粤语；只标了「中文」、
  抽样认出是繁体的那条在播放列表里改标「繁体中文」。在线那条一律标成「简体中文-(智能)」这样的名字（用户要求；`osLabel` 按语种现算，老记录也一样）。
- **怎么找**：先按文件哈希（命中的字幕与这个文件逐帧同步），再按 TMDB 编号（配了 `TMDB_API_KEY` 时）或片名 + 年份；剧集带季 / 集号。
- **要什么**：简体 → 简英双语 → 繁体（逐字转成简体）；一条字幕都没有的片子，没有像样的中文时才要英文。
  每部片都会查一次，下载配额按账号算（免费账号每天约 20 条）：片库大时建议 VIP，或者只在打开详情页的那几部上花配额（现在就是这样）。
- **怎么挑**：哈希命中 > 发布名接近 > 帧率一致 > 可信上传者 > 下载量；机翻 / AI 翻译、只翻外语部分的往后排；条数太少、时长对不上片长的跳过。帧率对不上时下载时换算。
- **对时间**：见下一节。只动在线这一条，内封与外挂字幕原样不动。
- **没找到**：7 天后再查；配额用完：等它重置；接口出错：1 小时后再查。

#### 在线字幕自动对齐

哈希不一致的在线字幕是给别的版本做的，常见三种错位：整体早 / 晚几秒（片头 logo 不同）、越往后差得越多（25 帧的 PAL 版、
24 与 23.976 帧之差）、中途一截一截地错开（加长版、电视版删掉的广告空档）。Worker 拿这个文件自己的字幕当「时间参照」，
把在线那条对上去：

- **参照**：内封字幕（时间就在 MKV 的 Cues 里，一个字节都不用多读；文字轨优先，PGS / VobSub 图形轨只有时刻也能用，
  取条数最多的那条）> 同目录外挂字幕；都没有时，用 OpenSubtitles 上与这个文件哈希一致（就是为这个文件做的）的任意语种字幕——
  为此多花一次下载配额，只在本地没有参照、选中的又不是哈希一致的时候。只取时间、不看内容，所以英文字幕也能给中文字幕当参照；
  forced 字幕（只翻外语对白的那种）不当参照。
- **算法**（与 alass / ffsubsync 同一思路，按「事件」对齐）：两边各取字幕出现 / 消失的时刻，出现只和出现比、消失只和消失比，
  两两相减投票找偏移；每个候选帧率比各投一次。再把全局投票里的几个高峰当候选偏移，逐条字幕动态规划选用哪个偏移、
  每换一次扣分——自然切成几段，切点落在两条字幕之间（平手时取空档最大处）；每段要比用相邻段的偏移明显对得更好才保留；
  最后每段在 ±0.4 秒内用 20 毫秒的格子细调。帧率比也按切段后的总分选，台阶式的错位不会被误认成帧率差。
- **核对**（宁可不改，也不能改坏）：字幕按单双条分成两半，各自独立对齐，再拿去给另一半用，对上的比例都要显著高于随机水平；
  整体上对齐后要比随机水平高 10 个百分点、比对齐前高 4 个百分点。和这部片对不上的字幕找到的「峰」是凑出来的，换一半就不灵，
  于是原样不动。
- **存法**：记录里存原始时间和对齐参数。参照以后变好了（比如记录是直连那边先建的，只有外挂可参照）会重算一次再存回去；
  HLS 字幕分段的缓存键和直连的字幕链接都带着对齐结果的指纹，换了对齐不会读到旧时间。`/info.json` 的 `online.sync`
  写着用了哪条参照、帧率比、每段偏移、对齐前后对上的比例、交叉验证的分数，排查时看这里。
- **开销**：两小时的片子约 0.1 秒 CPU，每个文件只算一次。

## 网页版（`web/index.html`）

tv.cuven.us 是一个单文件 SPA（Stream · Cinematic Edition），直连同一个 Stream Worker。播放全部在页面里完成，不依赖 Infuse，
续播进度记在本地。下面是它的主要行为：

- **登录**（2026-12-14 起和 App 同一个账户后端 security.cuven.us；页面里的 `CuvenID`）：电子邮件 + 密码；「忘记密码？」= 邮箱验证码 →
  设定新密码；光学配对（粒子云，批准以后直接拿到登录令牌）；本机通行密钥的「面容 ID」快速登录（第一次在这台设备上登录时问一次）。
  令牌在 localStorage 里，几个标签页共用、换令牌排队。旧的 check.cuven.us 账户不迁移。
- **账户**：点头像是一张弹层：名字、邮箱、登录的设备（和 App 同一份清单，能让别的设备退出）、退出登录。
  退出会让后端作废这次登录（没网时先在本机退出，联网后补发）；开着面容 ID 快速登录的还可以选「退出，保留面容 ID 登录」：
  不在后端登出，登录停在本机，面容验证后回来。被别处登出、账户停用时，登录页写明原因。
  观看进度、搜索记录只在这台设备上，按账户分开存：换了人登录，上一个人的收起来，换回来还在。
- **告知页**：使用条款和隐私政策要同意；通知可以不给（以前不给就进不去）。

- **点「播放」→ 加载画面 → 系统全屏播放器**，没有自绘的播放页与控件：
  - 点下去到真正开播之间是加载画面：背景逐像素复刻 Framer「Aurora Flow」组件（参照 homely-mindset-354396.framer.app
    那一份的参数，两遍 WebGL2，手指按住拖动会扭动光带），中间叠「Cuven max」，下面是 iOS 更新式的胶囊进度条，
    再下面一句句模糊消散、模糊进入地轮播「请保持屏幕亮起 → … → 即将完成」（停在最后一句）。进度按真实阶段推进
    （拿到片源 → 元数据 → 首帧 → 可以播 → 开播），开播前不会走满；开播后背景停止渲染，把 GPU 留给解码。
  - Apple 设备（iPhone / iPad / Mac 的 Safari）：`<video playsinline>` 在点按的手势里就起播，先在加载画面后面缓冲，
    真正开始播放（`playing`）的那一刻调 `webkitEnterFullscreen()` 进系统播放器（杜比视界 / HDR、音轨与字幕菜单、
    画中画、隔空播放都是系统的）。只进一次，之后的缓冲、拖动不会把人拽回全屏。
  - 其它浏览器：点下去的那一刻把播放层整块全屏（加载画面就在全屏里），开播后淡出，用浏览器自带的控件。
  - 关掉系统播放器（「完成」/ 下拉 / Esc / 返回键）就回到原来的页面，底下的详情页原样留着。进画中画时接着放。
  - 点下去马上又按返回（全屏还没进去就关了）：全屏请求随后照样落定，原来整页会留在藏起来的播放层的全屏里 —— 黑底、点哪都
    没反应，只能按 Esc。现在关掉之后会盯一阵（约 6 秒）：全屏晚到就退掉，退出请求被浏览器吞了就再发一次。
  - 全屏进不去时（权限 / 环境不允许），黑底层本身就是一个带原生控件的播放器，照样能看。
- **起播**：打开详情页时就把签名和 HLS 索引（`info.json`）取好。点下去的那一刻片源就有，在同一个手势里设片源、`play()`
  （iOS 从此允许出声播放、之后进全屏不必再要手势）。预热没赶上时，手势里先 `load()` 把元素解锁，片源回来再播。
- **片源**：Safari / iOS 上 MKV 走上面的 HLS 链路，MP4 / MOV 和其它浏览器走 `/stream` 直连。
- **字幕**：HLS 的字幕在主列表的字幕组里，中文（简体优先）默认开启，由系统播放器显示和切换。直连时自动挂上同目录外挂字幕，
  中文默认打开（浏览器按系统语言自己再开一条时会被扳回来，不会两条叠着出）。
- **优选入口**：Worker 配了 `EDGE_HOSTS` 时，页面会在空闲时实测各入口（`/api/edge/ping`），选最快的来放片，6 小时测一次；连不上就退回默认入口并忘掉它，10 分钟后重测。
- **续播**：进度记在本地（`play_progress_v1`）：每 5 秒、暂停、关闭、切到后台各记一次。再次打开从上次的位置继续；
  看完自动清掉。「继续观看」卡片上有进度条。
- **剧集**：播完在系统播放器里直接接下一集（快播完时就把下一集预热好）。
- **出错**：先问清原因再说。签名过期时换新签名从原位置重连（最多两次）；没网时等网回来自己接着放；服务器忙自动再试两次；
  片子挪走了按挪动表换到新位置接着放，真没有了才说不在片库里。文件本身转不了 HLS（比如缺 Cues）时，直接显示原因。
  浏览器放不出这部片子的声音（DTS、TrueHD、E-AC-3）时画面照放，播放器里说一句；放不出画面就停下来说明。
- **iPhone Duo**：按 Safari 27.1 实测视口适配：折起竖拿 382×580（加到主屏幕的 App 里是 466×678）、折起横拿 594×368、
  展开竖拿 669×825、展开横拿 951×543。
  - **全新导航栏（折起竖拿）**：底部那条胶囊换成贴右缘浮着的一枚竖向玻璃胶囊，只放图标，自上而下是主页、资料库、搜索，
    头像（圆形）垫在最底；选中那一项是白色图标 + 一圈柔光圆底，其余是灰色，文字收起（读屏照读），右手拇指一伸就到。
    胶囊 54 宽（按钮 44，够 Apple 的最小点按尺寸），挂在屏幕中线偏下一点（中心在 55% 高处），不再贴底。
    进搜索时搜索场到顶部、胶囊收成头像圆钮（留在胶囊最底下那一格），收起搜索又回到一整枚。它浮在内容上，内容不让位；大图底部的暂停钮与轮播点
    居中到这一列左边那块，不伸到导航底下。外屏右侧有一整列安全区（状态栏竖着排在右上角，实机约 84px）：导航放进这一列、
    居中在状态栏下面（与 Apple TV 一样），不在安全区以内再缩，否则会被推到屏幕中间压住内容。
  - **首页大图（折起竖拿）**：一打开就是卡片态，不再先铺满整屏、往下一滚才收成卡。大图那一块占满一整屏（别的手机是 85%），
    从屏幕最上沿铺到最下沿（状态栏在右边那一列，顶上没有要躲的），卡就落在这一屏里：能放内容的是右侧那一列以左的那块
    （Safari 的视口本来就只有 382 宽），卡落在左边那块、左右露出邻卡，右邻那张从导航底下露一条边。卡上跟别处的卡片态一样
    只留海报与片名（年份胶囊、播放 / 详情钮收起），片名与卡下的圆点同一条中线，圆点在 Home 指示条之上；点中间那张开它的
    详情页（播放在详情页里），点露在两边的邻卡就翻到那张。没有「吸在顶上从大图收成卡」那段行程，往下滚大图就跟着页面走；
    头一帧就是卡片的几何，不会先闪一下整屏大图。卡下不是别的设备那条与卡同宽的进度条，而是 iOS 页码控件那样的圆点胶囊：一枚紧凑的
    玻璃胶囊居中在卡下，一张一颗点，当前那颗纯白、略大，其余半透明，点哪颗跳到哪张（卡片态照旧不自动轮播）；片单超过 8 张时
    只排 8 颗、跟着当前那张挪，还有更多的那一端最外两颗渐小（现在片单最多 6 张，都排得下）。收起的文案也按这块屏排：片名 → 「年份 · 类型」胶囊 → 按钮
    （片名下那行类型 · 片长 / 严选标不出，年份胶囊挪到它的位置）。认 Duo 看屏幕本身：折起的外屏 466 宽，别的 iPhone 最宽 440；不看视口，
    因为 Safari 的页面缩放会改视口（440 宽的 Pro Max 放大到 115% 只剩 383 宽）。其它 iPhone 与安卓机照旧底部胶囊。
  - **资料库（折起竖拿）**：右侧那一列归状态栏与导航（主屏幕 App 里是那一整列安全区，实机约 84px；Safari 里是导航自己那一条）。
    展映的背景视频、剧照、压暗层、片名、介绍面板都收在这一列以左，不越过它的左缘，那一列底下是黑的 —— 整个视图让出这一列，
    满屏倍数按视图宽度量，画面跟着收窄。画面右上角那个播放 / 暂停钮（带预告片进度环）不在画面上了：进资料库时，
    导航胶囊里「资料库」那一格让位给它：图标淡掉、格子并拢，播放 / 暂停顶上它的位置；一进一出，胶囊不长不缩、
    中心仍在 55% 高处；离开资料库就倒回来，「资料库」图标长回原处。它显示眼前那一章的状态，点下去转给那一章自己的钮；
    介绍面板盖住画面时跟着变灰。选中项的玻璃包住它（选中的还是资料库，只是此刻长成了播放钮）。预告片一律静音，没有声音钮。
    顶上的「资料库」标题不再是一条黑底、和画面之间一道硬边：画面一直铺到屏幕最上沿，标题浮在上面，底下是一层渐进模糊 ——
    越往上越糊、越暗，往下慢慢淡掉，没有边（四层 backdrop 模糊叠起来，每层模糊加一档、遮罩往上收一截，再垫一层由暗到透明的渐变）。
  - **侧边导航条（展开、横拿）**：横拿且高 ≤ 600（折起 / 展开横拿，手机横拿也算）或竖拿宽 600–720 时，
    底部那条胶囊换成贴左缘的竖向导航条，搜索圆钮在它下方；内容区整体右移让出这一条，底部不再为导航留空。
    翻开、合上、转屏时直接换形态。展开的 Duo 认屏幕（内屏短边 669，别的 iPhone 最多 440），不论横竖、视口多高
    一律用侧边导航条 —— 只看视口的话，主屏幕 App 横拿（视口 669 高）、Safari 横拿一滚动工具栏收起（视口长过 600）
    都会跳到底部胶囊。
  - **搜索**：两种侧边导航下，搜索场都在顶部横向展开，最近搜索的胶囊在它下方往下排。
  - **翻开 / 合上**：实机上视口与屏幕尺寸不一定同一刻更新（合上那一下 `screen` 可能还是内屏的尺寸），
    所以除了媒体查询的变化，resize / 转屏 / visualViewport 也都重判形态，每次变化后再补查两次（250ms、900ms），
    导航不会卡在展开时的形态上。换形态那一下导航直接跳到新尺寸、不补间：换完当场把样式算一遍，等真画出一帧才放开补间 ——
    原来只关 120ms，合上时页面若正忙（整页按新尺寸重排重绘）、这段时间里一帧都没画，胶囊里的格子就从展开时的尺寸慢慢缩回来，
    选中项的玻璃也半透明着。换了形态，选中指示器、折射玻璃、大图的形变进度与行程、瀑布流列数都按新版面重算；
    新导航里被 CSS 藏起来的折射画布不再画（省电）。
  - **安全区 / 避让**：横拿时导航条在 `safe-area-inset-left`（灵动岛那一侧）之内，内容区右侧让出 `safe-area-inset-right`；
    提示胶囊、toast 居中到内容区。报两块屏的折叠屏（书本姿态）上，提示与底部弹层挪到右半屏，不压折缝。
  - **矮屏**：首页主视觉、资料库展厅、详情页剧照、欢迎页原来带着按竖屏手机定的最小高度，片名、按钮、轮播点会落进导航条下面；
    现在矮屏下刚好一屏。
- **Mac 与大屏**（MacBook Air / Pro、iMac、Studio Display、Pro Display XDR，外接显示器同理）：
  - **尺寸**：macOS 的「looks like」分辨率已经换算好物理尺寸，导航条、按钮这些「系统件」保持原样（和系统 App 一样）；
    内容随窗口宽度连续地长（clamp + vw 插值，Mac 的十几种 looks-like 每种都对）：1920 宽时与原来一致，到 XDR 的 3008 时
    竖卡 236 → 312px、横卡 440 → 580px，分区标题、卡片字、首页片名与按钮、详情页字号约大 1.25 倍；详情页正文宽 600 → 1000px。
    1680 以下（所有 iPad、iPhone）一条都不变。
  - **首页大图**：原来 860px 封顶，在 Studio Display / XDR 上只占上半屏、下面整整一截黑；现在宽屏上放到 85vh
    （竖放的显示器另有上限，不会把剧照裁成一条竖缝）。
  - **清晰度**：按图在屏上实际占的物理像素取图，原来写死的那档是下限（iPhone / iPad 的取图逐张不变）：
    Retina Mac 上首页大图、详情剧照、片名 logo 取原图，Apple TV 大图按需要取到 3040–3840px（原来 1600 / 1280），
    大屏上的卡片取 w780 / w1280。原图只在内存宽裕、网络不慢、不是手机屏的设备上取；Safari 不报内存、
    核数也可能报少，桌面级（能悬停、指针精确、屏宽 ≥ 1440）的机器单独认出来。横屏的首页大图先用 TMDB 的 16:9 剧照，
    不再拿 2:3 的 iTunes 海报去裁（XDR 上要放大 7 倍）。
  - **触控板 / 鼠标**：指针放到一排卡上，两侧浮出玻璃翻页钮，一次翻一屏（屏上能完整看到的张数）；
    iPad 接了妙控板 / 鼠标时一样有，手指触摸不出现。
  - **渐进清晰**：取了原图的地方下面垫着原来那档（w1280 / Apple TV 1600），先看得见，原图到了盖上去 ——
    慢一点的网络也不会因为几 MB 的大图迟迟不出画面。
  - **键盘**：`/` 或 ⌘K（Ctrl+K）打开搜索；正在打字、输入法组字、播放器或详情页开着时不响应。
  - **「今日推荐」开在第一名**：评分到齐后这一排会重排，而它开着 scroll-snap —— 原先吸在最左的那张卡被挪走时，
    浏览器会跟着它把整排滚过去，于是整排停在末尾（第 9–15 名），第一名反而看不见（各种设备都会）。重排后按原位置还回去。
  - **网速判断**：只有自家接口的成败算数。第三方（iTunes 搜索被内容拦截器 / 地区网络挡掉）、R2 直连失败不再被当成网慢 ——
    原来一台千兆网的 Mac 打开首页就可能被判进省流模式，海报全降一档；为 Retina 取的大图也不拿来计时。
- **片名匹配**（文件名 → TMDB，后端 `mtParse` / `tmdbMatch`）：原来是解析出一个片名、搜一次、拿第一条 ——
  片名里带年份的（《银翼杀手2049》《神奇女侠1984》）被截断、同名不同年与续集（《沙丘》1984 / 2021、《玩具总动员 3 / 4》）
  常认成更热门的那部、电影搜不到就随便拿一部剧顶上、详情页的 iTunes 海报也按片名拿第一条。现在：
  - 解析：中文名与英文名分开、上映年取最后一个合理的年份（片名里的年份留在片名里）、截到规格词或季集号为止、
    剥掉版本词（加长版、导演剪辑版…）、方括号里的站名与字幕组扔掉；样片 / 预告 / 花絮直接不认。
  - 打分：中英两种语言各搜一次、候选合并，按片名相似度（中文名 / 英文名 / 原名；罗马数字、数字词、全角、标点、
    变音符归一；续集号对不上压分）、年份（差两年以上压到认不上）、类型、票数打分；分数不够就不认。拿不准但年份对得上的，
    再取别名表与各语言译名（罗马音、繁体）比一次。电影认不上时只认片名几乎一样、首播正好那年的剧集。
  - iTunes 海报要片名、年份都对得上才用，而且只换海报，横向背景仍用 TMDB 的剧照。TMDB 没有海报时先用 iTunes 补。
  - TMDB 出错与「认不出」分开：批接口出错的那几项不回（前端过会儿再问），`__match: 2` 标明这里的 null 是确定的答案；
    出错不进缓存。缓存换代（后端 `tmdb-v9`、前端 `tmdb_cache_v8` / `cn_title_index_v2` / `itunes_cache_v2`），
    旧算法认错的结果整批重认（v9 / v8 起简要结果也带类型）；剧集表的 TMDB 信息也整批重认，剧照按剧集表认好的编号取
    （`/api/tmdb?id=&type=tv`）。
  - 总账（旧版后端算的 R2 副本）里年份与文件名差一年以上的那条不信，交给现在的匹配管线重认。
- **没有封面的影片 / 剧集不显示**：只认确定的答案 —— 后端明确说认不出，或认出来了但没有海报（iTunes 也补不上）；
  网络出错、超时不算。首页各排、今日推荐（名次重排）、首页大图、资料库、年份 / 文件夹页、搜索、剧集区都不排；
  已经在屏上的卡，答案一到就收起来（淡出 + 收拢，旁边的卡平滑靠过来，开着 scroll-snap 的行不会被带跑），
  一排收空了整段藏起来。答案记在本地三天，之后再问一次（TMDB 上可能补了海报）。
- **剧集字标**：
  - **深色字标自动反白**：字标都贴在压暗的画面上，可 TMDB 上不少字标（中文的尤多）是黑字，贴上去几乎看不见。
    挑着反、不是一律反：读一张缩小的同款字标（TMDB w154，带 CORS）的像素，只看实心部分，按相对亮度分暗墨（< 0.13，
    比 #666 还暗，在暗底上对比不到 3:1）与亮墨（> 0.3）；暗墨占七成以上、亮墨不到一成才算深色字标，叠一层反相再把色相转半圈
    （黑字变白字、深红变浅红，彩色点缀保留色相），字标的黑投影排在反相之后照旧是黑的。纯红这类彩色字标、白字黑描边、
    亮字暗投影都不动。结果按字标文件记在本地，下次一贴上就是对的；读不到像素（跨域、解码失败）就不反。
    剧集卡、剧集 hero、首页大图、资料库展映与贴纸、详情页的字标都走这一套（字标图的 load 在捕获阶段统一接住）。
  - **首页只出有字标的剧集**：首页年份轨道下那排剧集卡与「最新发行」hero 都是「画面 + 字标」的版式，没有字标的不出；
    资料库、年份页、搜索、详情照旧。只认确定的答案：TMDB 字标那一问问到了、确实没有（Worker 回包的 `logoChecked`，
    没问成时这份不进边缘缓存、浏览器只留两分钟），记三天；字标图本身读不到（404、解码失败）只记这一趟。
    已经在屏上的卡，答案一到就收起来（与没有封面的同一套收法）；hero 在拼之前先把字标取一遍，读不到的不上。
  - **统一高度**：剧集卡的字标一律 60 高、剧集 hero 一律 72 高，宽度跟着字标自己的比例走，只在会超出卡的内容区时按宽度收
    （同高的框里等比缩、底边对齐）—— 原来是「限高又限宽」，宽字标先被宽度卡住，一排卡上的字标高高矮矮。
- **登录页**：上半截是品牌区 —— Sky Pro 流体底图从白色面板上沿露出来，居中 Cuven max 字标，左上角圆形关闭 / 返回钮，
  打开时与登录成功时蓝色脉冲从字标向外扩。下半截是一整张白色圆角面板：「Cuven 账户」小字标、左对齐的大标题
  （输入电子邮件以继续）、浅灰填充的输入框、黑色胶囊主按钮、分割线、Cuven 账户体系说明；验证码、设定密码、面容 ID、
  成功页同一套样式。手机上面板贴到屏底、内容在面板里滚，输入法弹起时品牌区让出来；平板与 Mac 上收成居中的一张卡；
  矮横屏上字标压成一行、内容收在中间。
- **预告片**：资料库展厅的预告片原来全部来自 IMDb，而 IMDb 现在不接 Cloudflare Worker 的请求（每部片都回空，展厅只剩剧照）。
  现在 IMDb 给得出直链 MP4 时照旧用直链；给不出就用 TMDB 登记的 YouTube 官方预告（正式预告优先、官方优先、中文略优先），
  套成与 `<video>` 同样的接口放：静音自动开播、从第 10 秒进、进度环、给播放器让路都与直链一致，
  不经过 HLS，也不经过 Worker。地址晚到时条件一凑齐就挂上开播。「减弱动态效果」不再挡掉预告片（原来连播放钮都按不动）；
  省流量 / 弱网时只放剧照。
  - YouTube 自己的界面一样都不露，背景只有画面：手机上的嵌入播放器不认 `controls=0` —— 一开播、一恢复播放，片名条和
    「上一个 / 暂停 / 下一个」要亮两三秒，一暂停就铺满「More videos」和 YouTube 标志，片尾还有上传者的订阅 / 推荐画面。
    现在画面连续播满 3 秒、那层控件自己退掉以后才淡入（之前露的是这一章的剧照）；要暂停时先把画面隐去再让它停；
    缓冲卡住超过 0.7 秒先隐去；片尾 12 秒（短片 1.5 秒）之前先隐去、回卷到第 10 秒；字幕模块整个卸掉（系统语言触发的自动字幕
    `cc_load_policy=0` 关不掉）。
  - 一律静音，不许开声音：展厅每一章原来那个静音 / 取消静音的钮拿掉了（Duo 胶囊里那一格也是），YouTube 预告只会被 mute、
    从不 unMute；直链 `<video>` 被谁打开了声音（系统的媒体控制之类）就立刻关回去。「即将上线 / 院线热映」轮播里的预告片同样一律静音。
  - 从第 10 秒进：跳过片头的厂标、分级卡，一露面就是正片画面；loop 回卷、片尾回卷也回到第 10 秒。长过 25 秒的才跳，
    短片段（花絮、片段）从头放。「即将上线 / 院线热映」轮播里的预告片一样从第 10 秒进。
- **不出规格小标签**：卡片（首页各排、继续观看、搜索结果）、年份页列表（电影、剧集）、资料库展厅介绍下面那排小胶囊，
  原来挂着 DV / HDR、8K+、高动态、4K / 1080p、杜比视界这类规格小标签，现在一律不出：卡片底下只写年份，年份页只写类型，
  展厅那排胶囊只留评分；剧集卡底部只留名字（原来名字下面那行「第 1 季 · 4K · 杜比视界」小字不出）。
  详情页照旧（「格式」一行、画面质量与音频那几块都不变）。
  - 卡片底下只剩年份一行之后，年份的头一个字被切掉一角（「2026」的 2）：卡自己带圆角（海报 inherit 它）又挂着
    `contain: paint`，绘制按带圆角的卡框裁，而卡框下沿正好是年份那行字的下沿，左下角的圆弧压在第一个字上。
    现在竖版、横版卡的卡框往下多撑一个圆角半径、再用等量负外边距收回：圆弧落到字下面的空白里，版面一像素不动。
- **今日推荐**：每一张是「名次 + 海报」：海报左边一枚大号描边数字（只描边、不填色），海报盖住数字的右缘，
  两位数（10 起）那一格放宽；海报下不再写片名（海报上印着，读屏照读「第 N 名，片名」）；两周内入库的片在海报底边居中
  挂一枚红色「最近添加」。所有设备一样。
- **片名一律中文**：卡片（首页各排、继续观看、今日推荐、搜索、资料库、年份页、文件夹页）、文件弹层、播放器与「正在播放」
  都用中文片名：总账 → 本地中文名索引 → 海报管线拿到的 TMDB 中文名，都没有才用文件名里的原名；中文名一到，卡上原位换字。
- **弱网 / 断网**：
  - 判断：Chrome / Android 读 `navigator.connection`；iOS Safari 只量纯网络的信号（图片 CDN 的下载时长、接口有没有回来）。
  - 弱网时：图片降一档、海报并发减半、预告片不挂、请求超时放宽。
  - 片库清单存了本地副本，网络 3.5 秒内没回来或断网时先用它开张，网络回来后自动换成新的；剧集表同样。
  - 后端没有总账时记 12 小时，开张不再先撞那几个 404。
  - 断网 / 恢复 / 进入省流模式时顶部有一枚提示胶囊；恢复后没加载出来的海报自动重排。
  - 播放加载画面的文案轮完还没开播时，如实提示「网络较慢，正在为您缓冲」。
- **年份页**（首页年份胶囊「查看电影和剧集」进去的那一页）：照 Apple TV「全部 … 剧集」那种列表排，一行一部 ——
  左边竖版小海报（取 w185），右边中文片名、类型（「科幻 · 冒险」），最右一枚「…」；行与行之间一条发丝线，
  从文字那一列起头。电影一组、剧集一组（剧集副标题是「类型 · 全 N 集」）。点整行进详情；「…」在电影上是
  「播放」，在剧集上是「继续看（或从第 1 集看起）/ 查看分集」。宽屏上排成几列，每列各是一条列表；
  iPhone Duo 折起竖拿时列表右端让出右缘的浮动导航。类型来自 TMDB 搜索结果自带的类型编号，批接口不为它多花请求。
- **返回**：年份页、文件夹页的返回钮悬浮在左上角，往下翻也在（播放时被播放器盖住）。这两种页面记了历史：
  iOS 边缘右滑、安卓返回键、浏览器后退、Esc 都回上一页。在这两种页面上开详情再关掉，仍停在原来那一页。
- **正在播放**（锁屏 / 灵动岛 / 控制中心）：中文片名、集名、海报、播放 / 暂停状态、进度，后退 / 前进 10 秒、拖动、停止；
  关掉播放器时整块撤掉，静音的预告片不会占用它。

用到的后端接口：`/api/stream-sign`（v25 起多返回一个 `hls` 字段）、`/hls/<token>/info.json`、
`/hls/<token>/master.m3u8`、`/stream/<文件名>?path=`。后端还是旧版（没有 `/hls`）时，MKV 会退回直连。

## 部署

### 网页版（tv.cuven.us，Worker `cuven-tv`）

一共三个文件：`index.html`、光学配对的 `pair.js` 和 `pair-density.png`。两种发布方式都行：
- `CLOUDFLARE_API_TOKEN=… python3 tools/tv-deploy/deploy.py`：把三个文件作为模块打进一个小 Worker（`tools/tv-deploy/worker.js`），
  只用普通的脚本上传接口。线上目前就是这样发布的。账户编号、Worker 名可以用 `CLOUDFLARE_ACCOUNT_ID`、`CUVEN_TV_SCRIPT` 覆盖。
- `cd web && npx wrangler deploy`：`web/wrangler.jsonc` 把这个目录当作纯静态资源上传（配置文件与 `.wrangler/` 由 `web/.assetsignore` 排除），
  没有对应文件的路径都回 `index.html`；也可以在控制台给这个 Worker 接上 Workers Builds（连接 `main`，路径 `/web`，构建命令留空，部署命令同上）。

**不要**把 `index.html` 包成一个字符串贴进控制台的编辑器：那样所有路径都回首页，`/pair.js` 拿到的是 HTML，网页的光学配对会「加载失败」。
自定义域名在控制台里绑定，两种发布都不会改动它；`name` 必须与控制台里这个 Worker 的名字一致。

### Stream Worker（stream.cuven.online）

把 `Stream_v25.js` 原样部署到 stream.cuven.online 那个 Worker（控制台粘贴，或者 wrangler）。建议用 **Workers 付费计划**：
一个 4K remux 分段大约消耗 20~40 ms CPU，免费计划每次请求只有 10 ms 上限。

线上一直是用 Cloudflare API 发的（v25.25 也是），分两步，中间核对一次：

1. 传成一个新版本、先不给流量：`POST …/workers/scripts/<Worker 名>/versions`（multipart：`metadata` + `worker.js`，类型 `application/javascript+module`）。
   元数据里 `keep_bindings` 写上现有的绑定类型（`plain_text`、`secret_text`、`r2_bucket`、`kv_namespace`），变量、密钥、R2、KV 原样留着；
   `compatibility_date`、`placement`（现在是指定区域）照线上现在的填。传完读一下这个版本，核对绑定一个不少、放置区域没变。
2. 建部署切流量：`POST …/workers/scripts/<Worker 名>/deployments`（`strategy: percentage`）。想先在线上域名上试：把新版本以 0% 挂进部署，
   请求带 `Cloudflare-Workers-Version-Overrides: <Worker 名>="<版本号>"` 的走新版本，别人不受影响；没问题再切到 100%。要退回就再建一个指回旧版本的部署。

每分钟一次的定时任务是 Worker 级的设置，不随版本变。变量、密钥和绑定（只写名字；值放在 Cloudflare 里，不进仓库）：

| 名字 | 类型 | 默认 | 说明 |
| --- | --- | --- | --- |
| `DROPBOX_REFRESH_TOKEN`、`DROPBOX_APP_KEY`、`DROPBOX_APP_SECRET` | 密钥 | — | Dropbox 授权；`DROPBOX_APP_SECRET` 同时用来校验 webhook 的签名 |
| `ROOT_FOLDER` | 文本 | 空（Dropbox 根） | 片库根目录 |
| `TV_FOLDER` | 文本 | `/ram2` | 剧集目录 |
| `TMDB_API_KEY` | 密钥 | — | 海报、中文片名、剧集、预告片都靠它 |
| `FILE_CACHE` | R2 绑定 | — | 片库快照、剧集表、Apple TV 素材索引、在线字幕、重复影片记录；没绑时退到边缘缓存 / 内存 |
| `LIB_STATE` | KV 绑定 | — | 可选，只存库版本指针（读得快一点）；没绑就读 R2 |
| `AUTH_SECRET` | 密钥 | — | 可选的访问保护：Cookie 门 + 签名直链 / HLS 路径签名。注意下面「上线前检查清单」里关于 App 的那一条 |
| `STREAM_SIGN_TTL` | 文本 | `43200` | 签名直链有效期（秒） |
| `EDGE_HOSTS` | 文本 | — | 优选入口，逗号分隔、可带端口（现在是 `edge1.cuven.online,edge2.cuven.online`） |
| `EDGE_PROBE_BYTES` | 文本 | `262144` | 网页版实测时每个入口下多少字节 |
| `APP_RUNTIME` | 文本（JSON） | 代码里的默认 | App「获取软件更新」下发的配置，见上面「优选入口与运行时配置」 |
| `HLS_DISABLE` | 文本 | — | 设为 `1` 关闭 HLS，MKV 回到直连 |
| `MP4_PSFIX` | 文本 | 开 | 设为 `0` 关闭 v25.9 / v25.10 的 MP4 修补（参数集只在码流里、或视频轨被停用的片子又会只有声音） |
| `HLS_SEG_SEC` | 文本 | `6` | 分段目标时长（2~10 秒） |
| `HLS_DV_MODE` | 文本 | `auto` | `auto`：按 Apple 规范；`dvh1`：P8 改用 `dvh1` 样本入口；`off`：不发杜比信令（按 HDR10 播放，P5 除外）。主列表加 `?dv=` 可临时覆盖 |
| `HLS_WINDOW` | 文本 | `3` | 每段并行回源的切片数（1~5；加上开头直通那一路，每次调用最多 6 条连接） |
| `HLS_PREFETCH` | 文本 | `1` | `0` 关闭分段预取与边缘缓存、字幕借道。`*.workers.dev` 上 Cache API 不生效，自动关闭 |
| `HLS_STALL_MS` | 文本 | `8000` | 分段回源静默多久就重连（v25.8） |
| `HLS_OPEN_MAX` | 文本 | 按切片数 | 每段的回源连接预算；默认取 `STREAM_OPEN_MAX` 和「2 + 切片数 + max(16, 切片数)」里大的那个（v25.8） |
| `STREAM_HEDGE_MS` | 文本 | `400` | `/stream` 首个响应头慢过这么久就再发一路（对冲），`0` 关闭 |
| `STREAM_STALL_MS`、`STREAM_RESUME_MAX`、`STREAM_OPEN_MAX` | 文本 | `20000`、`8`、`36` | `/stream` 的静默看门狗、连续无进展重连上限、整次请求的上游预算 |
| `SEEK_BURST_MB`、`SEEK_CHUNK_MB`、`SEEK_WINDOW`、`SEEK_CHUNK_CACHE`、`SEEK_BURST_AT_START`、`STREAM_PREWARM_RANGE` | 文本 | `16`、`4`、`3`、开、关、关 | `/stream` 拖动后的并行预读 |
| `AUTO_FOLDER` | 文本 | `/auto` | 传完就能播放的那一层，`off` 关闭 |
| `AUTO_TV_SUB` | 文本 | `ram2` | `/auto` 下面放剧集的那一层，`off` 不分层 |
| `AUTO_SYNC_KEY` | 密钥 | — | 可选，`/api/auto/sync` 的口令（请求添加那边填 `STREAM_SYNC_KEY`） |
| `OPENSUBTITLES_API_KEY`、`OPENSUBTITLES_USERNAME`、`OPENSUBTITLES_PASSWORD` | 密钥 | — | 在线字幕，见上面「可选：OpenSubtitles 自动补字幕」；`OPENSUBTITLES_DISABLE=1` 关闭 |
| `AUDIO_TX` | 服务绑定 | — | 转码 Worker；或者用 `AUDIO_TX_URL`（文本）+ `AUDIO_TX_KEY`（密钥）走公网地址 |
| `RESEND_API_KEY`、`MAIL_FROM`、`MAIL_TO`、`MAIL_TZ` | 密钥 / 文本 | `MAIL_TZ` 默认 `Europe/Paris` | 重复影片巡检的报告邮件；`MAIL_TO` 不设就不发 |
| `DUPE_CRON`、`DUPE_HOUR`、`DUPE_MIN_MB`、`DUPE_MAX_DELETE`、`DUPE_AUTO_PRUNE` | 文本 | 开、`1`（UTC）、`200`、`50`、关 | 每天一次的重复影片巡检；默认只报告，`DUPE_AUTO_PRUNE=1` 才会自动删文件。`DUPE_MIN_MB` 也是自动清理（v25.26）删电影的下限 |

另外两样不在变量里：**Cron 触发器**（每分钟或每 10 分钟，片库增量预热的兜底）和 **Dropbox webhook**
（Dropbox App Console → Webhooks → `https://stream.cuven.online/dbx/webhook`，上传后约 2 秒就能看到）。

用 wrangler 部署时，R2 与 KV 的写法：

```toml
[[r2_buckets]]
binding = "FILE_CACHE"
bucket_name = "<你的桶>"

[[kv_namespaces]]
binding = "LIB_STATE"
id = "<KV 的 id>"

[triggers]
crons = ["* * * * *"]
```

### 可选：DTS / TrueHD 转码 Worker（`audio-tx/`）

Workers 不允许运行时编译 WASM，所以转码器是一个单独的小 Worker（精简的 FFmpeg 6.1.1：DTS、TrueHD、MLP、
Opus、Vorbis、MP2/MP3、PCM 解码器 + AC-3 编码器 + libswresample，编成 1 MB 的 WASM，已编好放在仓库里）。
它要 Workers 付费计划（一个 6 秒分段的转码要几十到一两百毫秒 CPU）。

**开启只要两步，都在 Cloudflare 控制台里点：**

1. 部署转码 Worker（与前端 cuven-tv 同一种方式，用 Workers Builds 从仓库部署）：
   Workers 和 Pages → 创建 → 导入存储库 → 选这个仓库，然后填
   - 项目名称：`cuven-audio-tx`（必须是这个名字，与 `audio-tx/wrangler.toml` 一致）
   - 根目录：`audio-tx`
   - 构建命令：留空
   - 部署命令：`npx wrangler deploy`

   也可以在本机 `cd audio-tx && npx wrangler deploy`。
2. 把主 Worker（`stream.cuven.online` 那个）接上它，两种方式任选其一：
   - **Service Binding**：主 Worker → 设置 → 绑定 → 添加 → 服务绑定，变量名 `AUDIO_TX`，服务选 `cuven-audio-tx`。
   - **公网地址（不用绑定）**：转码 Worker 挂自定义域名（`audio-tx/wrangler.toml` 里写的是 `audio.cuven.us`，
     每次构建都会保留）。然后：
     1. 转码 Worker → 设置 → 变量和机密 → 添加，类型选「密钥（Secret）」，名称 `AUDIO_TX_KEY`，值随便一串够长的随机字符。
     2. 主 Worker → 设置 → 变量和机密：添加文本变量 `AUDIO_TX_URL` = `https://audio.cuven.us`，
        再添加密钥 `AUDIO_TX_KEY`，值和上一步**完全一样**。

     密钥是为了挡住外人：自定义域名谁都能访问，不设的话任何人都能拿它转码、耗你的 CPU。
     配了之后，不带或带错密钥的请求一律 401。

   设没设密钥都有上限：一次最多转 2000 帧（64 秒；正常一段 6 秒约 188 帧，关键帧隔半分钟的约 940 帧），多了回 413，
   头解不开、对不上正文的回 400，都不动手转。一块声音解出来最多 4 秒（按采样率、声道数算；MP2 / MP3 是一块 16 KB），
   多了也回 413；转的时候内存过了 96 MB 就停手，回 500。声音比画面短的片子，片尾几段一个音频块都没有，照样回整段静音。
   `GET` 的回答里带着 `max=2000`，看得出线上是不是有上限的这一版。

打开 `https://stream.cuven.online/health`，「DTS / TrueHD」一行显示「✅ 已绑定，转码 Worker 在线」
（公网地址时是「✅ 经 audio.cuven.us，转码 Worker 在线，密钥一致」）就生效了；两边密钥不一样时会直接写「密钥不对」。
（健康页还会列出 TMDB、OpenSubtitles、剧集目录、访问保护是否配好。）

用 wrangler 部署主 Worker、走 Service Binding 的，等价写法是在主 Worker 的 `wrangler.toml` 里加：

```toml
[[services]]
binding = "AUDIO_TX"
service = "cuven-audio-tx"
```

接上后，这些音轨会以「英语 · 5.1」之类的名字出现在音轨菜单里（音轨名只写语种和声道，不写编码、不写转码细节）。如果片源只有 DTS / TrueHD，
转码轨就是默认音轨。转码轨的分段落在全局 AC-3 帧网格上，跨分段时先预热、并越过分段边界多读一点，
所以接缝处不会出爆音（测试里与原声对比 SNR 76 dB 以上）。转好的分段会进边缘缓存，拖动回看时不必重新转码。
没接时，这些音轨不进播放列表，播放页会给出提示。

从源码重建 WASM：`audio-tx/build.sh`（需要 emscripten 与 FFmpeg 6.1.1 源码）。

## 上线前检查清单

只写名字，不写值：密钥、口令、胡椒都放在 Cloudflare 或各自的服务里，不进这个公开仓库。

**Stream Worker（stream.cuven.online）**
- [ ] 部署的是仓库里的 `Stream_v25.js`（v25.12），Workers 付费计划。
- [ ] 密钥：`DROPBOX_REFRESH_TOKEN`、`DROPBOX_APP_KEY`、`DROPBOX_APP_SECRET`、`TMDB_API_KEY`；在线字幕 `OPENSUBTITLES_API_KEY`
      （加上 `OPENSUBTITLES_USERNAME`、`OPENSUBTITLES_PASSWORD`，用户名不是邮箱）；报告邮件 `RESEND_API_KEY`；转码走公网时 `AUDIO_TX_KEY`。
- [ ] 变量：`ROOT_FOLDER`、`TV_FOLDER`、`EDGE_HOSTS`、`MAIL_FROM` / `MAIL_TO`。`APP_RUNTIME` 只在要改下发配置时设，而且必须是合法 JSON、
      `version` 是 ≥ 1 的整数，否则照旧回默认那份。
- [ ] 绑定：R2 `FILE_CACHE`（强烈建议）、KV `LIB_STATE`（可选）、服务绑定 `AUDIO_TX`（或 `AUDIO_TX_URL` + `AUDIO_TX_KEY`）。
- [ ] Cron 触发器；Dropbox App Console 的 webhook 指向 `/dbx/webhook`。
- [ ] `AUTH_SECRET`：现在的 iOS App 直连 Stream 的接口，不带 Stream 自己的登录 Cookie（`Core/API.swift`）。设它之前先确认 App 过得了这道门，
      不然 App 取不到片库。
- [ ] 打开 `/health`：上半截全绿、快照有游标；「DTS / TrueHD」「TMDB」「OpenSubtitles」「剧集目录」「/auto」「入口」各行符合预期。
- [ ] `/api/app/runtime` 回的 `version` 和节点表对；`/api/edge` 列出了全部入口；拿一部 MKV 看一眼 `/hls/<token>/info.json`。

**入口**
- [ ] edge1 / edge2.cuven.online：Cloudflare for SaaS 的自定义主机名证书有效、Worker 路由在，`https://edge1.cuven.online/api/edge` 回的是同一个 Worker。
- [ ] pass.cuven.us：灰云 A 记录，`vps/pass-pro/install.sh` 最后的自检通过。要撤下节点：`APP_RUNTIME` 里 `pass.nodes: []`，`version` 加 1。

**网页版**
- [ ] `tools/tv-deploy/deploy.py`（`CLOUDFLARE_API_TOKEN`）或 `cd web && npx wrangler deploy`；`https://tv.cuven.us/pair.js` 回的是 JavaScript，不是 HTML。

**请求添加这条链**（各自的 README 里有完整步骤）
- [ ] 索引库（lb.cuven.us，v7.3）：`SITE_USER`、`SITE_PASS`、`TMDB_KEY`，R2 绑定 `R2`、KV 绑定 `KV`，`RECV_BASE` 或 `STREAM_BASE`；
      推 PikPak 要 `PIKPAK_USER`、`PIKPAK_PASS`；`GATE` 和请求添加的 `LB_GATE` 是同一串。
- [ ] 请求添加（tj.cuven.us，2.9）：D1 绑定 `DB`；密钥 `ADMIN_KEY`、`LB_GATE`、`LINK_KEY`，可选 `STREAM_SYNC_KEY`（= Stream 的 `AUTO_SYNC_KEY`）；
      Cron 每分钟；面板里填的 PikPak 账号和索引库的 `PIKPAK_USER` 是同一个，「测试登录」「测试影片库 / 传输」全绿。
- [ ] 传输（transfer.cuven.us，911）：密钥 `LINK_KEY`（= 请求添加的 `LINK_KEY`）、`VPS_PASS`；VPS 上的 rclone 有 `webdav:`、`pikpak:`、`dropbox:` 三个 remote。
- [ ] 几个 Worker 之间的版本要求和部署顺序：见 [request/README.md](request/README.md)「另外几个 Worker 要做的」。

**账号中心与光学配对**
- [ ] 账户后端 security.cuven.us 单独部署，源码不在这个仓库。配对规范或模型改了，要同时换 `web/pair.js` 里的 `SPEC` 和 `ios/Cuven/Pairing/` 下的模型文件（见 [pairing/README.md](pairing/README.md)）。

**App**
- [ ] iOS：`ios.yml` 绿，IPA 在 `refs/ci/ios-ipa/<分支>` 和 Release「ios-latest」。真机上走一遍：登录与光学配对、主页、详情、播放（断网再连上看自动恢复）、
      Cuven Smart Library（加一台、放一部 MKV 和一部 MP4）、请求添加、iPhone Duo 折起 / 展开 / 半折、iPad。有问题打开「播放器诊断」截图。
- [ ] Windows：`windows.yml` 绿，安装包在 Release「windows-latest」。

## 限制

**Stream Worker**
- 需要 MKV 的 Cues 关键帧索引（mkvmerge、MakeMKV、ffmpeg 产出的文件都有）。没有索引的文件返回 422，播放页自动回退直连。
- 不做自适应码率：始终是原始码率，4K remux 需要相应的网络带宽。
- 图形字幕（PGS / VobSub）无法转成 WebVTT，不会列出（但能给在线字幕当对时的参照）。
- 双轨式杜比视界（BL 与 EL 分在两条 MKV 轨道）按 HDR10 播放。单轨 P7（MakeMKV / mkvmerge 默认）会被正确转为 8.1。
- TrueHD Atmos 转码后是 5.1 声道床（没有开源的 Atmos 编码器）。E-AC-3 Atmos（WEB-DL）是直通的，Atmos 完整保留。
- MPEG-2、VC-1、MPEG-4 Part 2、VP8、VP9、Theora、ProRes 等进不了系统播放器，只能用 VLC 一类打开直链。
- 免费计划每次请求 10 ms CPU，高码率片源不够用；`*.workers.dev` 上 Cache API 不生效，分段预取自动关闭。
- Apple TV 素材和预告片来自 Apple TV 商店的接口，不是公开文档里的 API，对方改了要跟着改；对不上时退回 TMDB。
- 在线字幕受 OpenSubtitles 的下载配额限制（免费账号每天约 20 条）。

**App**
- iOS App 直连 Stream 的接口、不带 Stream 的登录 Cookie：Stream Worker 开 `AUTH_SECRET` 会把 App 挡在外面。
- IPA 和 Windows 安装包都没有签名：IPA 要用自己的 Apple ID 重签（免费 Apple ID 7 天过期），Windows 第一次运行会被 SmartScreen 拦。
- 半折播放面板、Duo 侧边一列要 iOS 27.1；用 Xcode 26 编的包在 Duo 上只能待在状态栏那一列左边。
- 改进兼容性开着时不能隔空播放；杜比视界 5 档没有能单独看的基础层，增强档也帮不上。
- 流畅插帧不处理杜比视界；HDR10 / HLG 插帧是实验项。插帧在半折、画中画、倍速、投屏、后台、过热、低电量模式下自动停。
- 预先缓存每部最多文件大小的一半、最多 3 部，而且要留出 max(5 GB, 总容量 10%) 的空间；「下载」要放得下整部。
- iPad 没开多窗口：全 App 只有一个播放器。
- Cuven Smart Library：一起看时，WebDAV、只在家里连得上的（IP 地址、内网）借不给朋友；有的公益服不许别人的 IP 连，云端也会被拒。隔空播放时电视直接从手机上取片子，要连着同一个网络；路由器不让设备互相连的（访客网络）只有声音，用屏幕镜像可以。整张蓝光 / DVD 的文件夹、有加密的光盘镜像放不了（Emby、Jellyfin 能转码的除外）。原盘的码率高（4K 的一秒七八十兆比特），网速跟不上会停下来等。
  要解码再编码的那几种（AVI、WMV、VC-1……）更费电；系统不让 App 在后台用硬件编码器，切到后台、画中画时放完缓冲的那一截会停，回来接着放。
  坚果云、群晖、Nextcloud、IIS 的 WebDAV 没有拿真的服务器试过，只照着它们的回应写了样例。
- 截图工作流只在手动运行时跑；App 的改动靠真机反馈确认，仓库里没有 iOS 单元测试。

## 测试

```bash
tests/make-samples.sh         # 用 ffmpeg / mkvmerge 生成样片（约 30 秒）
node tests/run.mjs            # Stream Worker：305 项回归（2026-12-01 跑过，全部通过）
node tests/lang.mjs           # Stream Worker：内容语言（lang=en，v25.25），40 项，不用样片
node tests/clean.mjs          # Stream Worker：片库自动清理（v25.26 – v25.33），260 项，不用样片
node tests/lib-report.mjs     # Stream Worker：片库自己出的清单（v25.31），19 项，不用样片
node tests/audio-tx.mjs       # 转码 Worker：大得离谱的请求不做，真分段照转，63 项，不用样片
node tests/web.mjs            # 网页版：需要 Playwright + Chromium（PLAYWRIGHT_PATH 可指定其 index.js）
node tests/web-play.mjs       # 网页版的播放和续播：断网、入口坏了、没声音、换位置、画中画、键盘，不用样片
node tests/web-pages.mjs      # 网页版的登录、账户、浏览：告知页、退出登录、返回手势、搜索、刷新片库，不用样片（后面写段名只跑那几段）
node tests/bench.mjs [样片…]   # 性能基准：每一段都切一遍，量 Worker 的 CPU（BENCH_REPEAT=3 取最好的一遍）

node index/tests/run.mjs      # 索引库
node request/tests/run.mjs    # 请求添加（智能凑批开 / 关各跑一遍）
node tests/ios.mjs            # App：对着源码查几处规矩；装了 swiftc（或 SWIFTC 指着它）时把只用 Foundation 的那几个文件编出来跑（ONLY=external 只跑那一份）
node tests/external.mjs       # App 外接影片库：从连上服务器到放完整条路，对着一台模拟的 WebDAV；在 Mac 上跑还会用系统播放器放一遍，设 CUVENTX_LIB 连本机转音轨一起查。这几份都要 swiftc，前面加 SWIFTC=路径
node tests/webdav.mjs         # App 外接影片库：WebDAV 客户端、从文件名认片；电脑上有 rclone、Apache、nginx 这些就拿真的服务器再跑一遍
node tests/emby.mjs           # App 外接影片库：Emby / Jellyfin 客户端，用录下来的回应；tests/emby/start-*.sh 能起真的服务器
bash tools/typecheck/check.sh # App 的片库、外接服务器、下载、云端同步：在 Linux 上真编一遍，半分钟；编出来的 $OUT/app 给下面这份用
node tests/login.mjs          # App 外接影片库：登录、权限、换线路，前面加 APP=<上面编出来的 app>
node tests/browse.mjs         # App 外接影片库：服务器的页面，点开榜单里的、补封面和字标，同上
node tests/plex.mjs           # App 外接影片库：Plex，对着假的 plex.tv 和 Plex 服务器，同上
node tests/remux.mjs          # App 外接影片库：MKV 换封装，和 Stream_v25.js 逐字节对照（要 ffmpeg、mkvmerge）
node tests/remux-mp4.mjs      # App 外接影片库：MP4 原样放、旁边的字幕接进去，同样逐字节对照
node tests/remux-audio.mjs    # App 外接影片库：本机转 AC-3 的库，和 audio-tx 对照，五到八分钟
node transfer/tests/run.mjs   # 传输（rclone 全部模拟）
dotnet run --project windows/tests/Cuven.Core.Tests   # Windows 的跨平台核心
```

这些测试都不需要网络和真实账号。iOS 没有单元测试；UI 测试在三个只手动运行的截图工作流里（见上面「打包与 CI」），其余靠真机反馈。
v25.7 的 `/api/app/runtime` 和 v25.8 / v25.8.1 的稳定性改动（singleFlight 寿命、预取交接、临时链接换新、空字幕分段）还没有单独的回归项；
全套 305 项在 v25.8.1 上照样通过，说明这些改动没有碰坏原有的行为。

Stream 的测试台直接运行 `Stream_v25.js` 的真实代码，并模拟 Dropbox（OAuth、临时链接、目录列表、带 Range 的下载，可放慢、可半路断流）
和 Cache API（与 workerd 一样：body 中途出错时 `put` 报错，但已写进去的那一截照样落盘）。
`audio-tx/tx.wasm` 存在时，会把转码 Worker 当作 Service Binding 挂上一起测，也测一遍公网地址 + 密钥那条路。

`web.mjs` 在 Chromium（桌面与 iPhone 模拟）里打开 `web/index.html`，所有发往 `stream.cuven.online`（以及测试用的第二入口）
的请求都交给本地运行的同一个 Worker。它检查这些行为：
- **加载画面**：点下去先出现、系统播放器还没打开；背景是 WebGL2 画的极光且在动；「Cuven max」字样；文案按顺序每 2.4 秒
  换一句；开播前进度只增不减、不走满；开播那一刻才进系统全屏，加载画面随后收起；桌面上加载画面在全屏的播放层里；
- **播放**：一点就进全屏，`play()` 在点击的手势里发起、片源当场就有；只用原生控件；暂停记进度、再次打开续播；
  退出全屏 / Esc / 返回键关掉播放器并释放视频，底下的详情页还在；点下去马上返回时全屏请求晚到、退出请求被吞，都会退干净；全屏被拒时黑底层照样能播；
- **系统播放器**（iPhone、Mac / iPad 的 Safari，用 `webkitEnterFullscreen` / `webkitendfullscreen` 的替身模拟）：
  开播时进系统全屏（只进一次）、关掉回详情页；预热没赶上时手势里先 `load()` 解锁；画中画里接着放、叉掉就停；
- **字幕**：直连挂外挂字幕，中文默认打开、只开一条；
- **剧集**：片尾就地接下一集，看完的那集清掉续播位置；
- **片源**：Chrome 上 MKV 走直连，模拟 Safari 时打开详情页就预热 `info.json`、点击的手势里就交出 HLS 主列表；
- **iPhone Duo**：五种实测视口（再加一次合上，以及实机那一列右侧安全区）下是右缘的全新导航栏（四项自上而下都在一枚胶囊里、只有图标、
  选中项有柔光圆底；胶囊不宽于 56、中心在 55% 高处；搜索时头像圆钮留在胶囊最底下那一格，收起搜索后回到一整枚；翻开再合上、屏幕尺寸晚一拍才更新时补查换回来；展开的 Duo 在主屏幕 App 横拿 / 竖拿、Safari 横拿工具栏收起时导航都在侧边）、侧边导航条还是底部胶囊，选中指示器对齐、主视觉的按钮与
  轮播点不被导航挡住、没有横向溢出；折起竖拿时一打开（没滚动）就是卡片态（左右露出邻卡，没有吸顶行程，往下滚大图跟着页面走）、
  片名与圆点同一条中线，卡停在导航左边，点中间那张开详情、点左边露出的邻卡翻到那张（不开详情、不开始轮播），
  卡下是居中的圆点胶囊（一张一颗，当前那颗纯白略大；点一颗跳到那张、不开始轮播；注入 11 张时只排 8 颗、两端渐小）；
  普通 iPhone、页面放大到 115% 的 Pro Max、382 宽的安卓机照旧底部胶囊、大图与文案照旧（一打开是全出血大图，往下滚才收成卡），
  收成卡片后照旧是与卡同宽的进度条；
  折起竖拿的资料库：展映收在右侧那一列以左（主屏幕 App 到 382、Safari 到 310，片名居中在左边那块），播放钮并进导航胶囊
  （「资料库」那一格让位、图标收掉，播放顶上它的位置，胶囊不长不缩、中心仍在 55% 高处，画面上不再有那个钮，也没有声音钮；
  点它暂停 / 接着放都转给眼前那一章，预告片始终静音），
  选中项的玻璃包住这两格、底部头像是圆形，离开后「资料库」图标长回来，标题那一条下面画面铺到顶、四层渐进模糊（越往上越糊），
  离开资料库那两格收回、胶囊回到原来的高；普通 iPhone 的资料库照旧铺满整宽、钮照旧在画面右上角；
  两种侧边导航下的资料库与搜索；
  折起横拿时欢迎页与详情页的关键按钮在第一屏；
- **没有封面的不显示**：认得出但没有海报的、TMDB 里没有的，屏上的卡收起来并记下；TMDB 这次出错的照常显示、不记账；
  今日推荐名次连续；再次打开时没有封面的从头到尾不被排出来，搜索里也不出现；
- **剧集字标**：合成的黑 / 深灰 / 深蓝字标判为深色、纯红 / 白字 / 白字黑描边不反；首页年份轨道里黑字标叠上反相变白
  （投影仍是黑的）、白字标不动；TMDB 上没有字标的、字标图 404 的不出现在首页那排与「最新发行」里，资料库年份页照旧四部都在；
  剧集卡字标统一 60 高（15:1 的超宽字标按卡的内容区收、不溢出），hero 字标统一 72 高；
- **今日推荐**：名次是海报左边的大号描边数字、1 起连续，右缘被海报盖住、底边与海报对齐；两位数那一格放宽；海报下不写片名、
  读屏报「第 N 名」；「最近添加」只挂在两周内入库的名次卡上；
- **登录页**：iPhone 与 Mac 上 Cuven max 字标在品牌区、底下是流体，白色圆角面板的上下顺序、左对齐标题、浅灰输入框、
  打开时的蓝色脉冲；Mac 上收成居中的卡；
- **Mac 大屏**：模拟 Apple Silicon 上的 Safari（不报内存、核数报 4）：14" MacBook Pro 的卡宽与大图高度与原来一致、
  Retina 上大图 / 剧照 / logo 取原图、Apple 图床按像素取、第三方失败不进省流模式；行翻页钮的出现、落点、翻一屏、翻回、收起；
  「今日推荐」重排后仍停在第一名；`/` 与 ⌘K 打开搜索、搜索框里照常打 `/`、详情页开着时不抢；XDR 上卡宽、大图 85vh、标题字号、没有横向溢出、大卡取大图、
  横屏大图用 16:9 剧照、详情正文宽；iPhone 与 iPad（横拿 / 竖拿）的取图与布局逐项不变；
- **预告片**：展厅预告片自动开播、给播放器与详情页让路后接着放；IMDb 不给直链时用 YouTube 官方预告（用替身播放器测：
  静音自动开播、从第 10 秒进、进度环、没有声音钮且从不 unMute、让路、离开时销毁；开播先不露、播稳 3 秒才淡入，字幕模块卸掉；
  片尾之前先隐去、回卷到第 10 秒；直链预告从第 10 秒进、一律静音（被打开也立刻关回去）；
  暂停前先隐去，YouTube 的暂停层露不出来）；
- **片名**：卡片先排原名、中文名一到原位换字，之后新排的卡一出来就是中文，中文名搜得到，「正在播放」也是中文名；
- **弱网 / 断网**：后端没有总账时记住、不再请求；连不上 Worker 时用本地副本开张；断网 / 恢复的提示；省流量模式下图片降档、预告片不挂；
- **规格小标签**：文件名写满 2160p / DV / HDR 的卡（竖版、横版）底下只写年份，首页与搜索结果里的卡一枚 `.tag-border` 都没有，
  展厅介绍那排胶囊没有 4K / 杜比视界，剧集卡底部只留名字；卡片底下那行年份不被卡的圆角裁到（字下面留出一个圆角半径，版面不动）；
- **年份页列表**：一行一部（竖版小海报在最左、2:3，中文片名，只有类型、没有规格小标签，「…」在行尾），发丝线从文字那一列起头，
  小海报取 w185；剧集一组排在电影下面；电影与剧集的「…」各弹各的菜单、不顺带点开详情，「查看分集」进剧集详情；
  宽屏排成几列、第一排没有顶线；折起的 iPhone Duo 上「…」不钻到右缘导航底下；开详情再关掉仍停在年份页；
- **返回 / 正在播放**：年份页、文件夹页的返回钮往下翻仍悬浮在原处，后退手势、点按、Esc 都回上一页并退掉那一格历史；
  「正在播放」的标题与播放 / 暂停状态，关掉播放器时撤掉；
- **其它**：优选入口实测与放片，Worker 自带 `/watch` 页的同样判定。

## 已验证（本地测试台：真实 Worker 代码 + 模拟 Dropbox）

- **视频直通**：HEVC 10bit HDR10（开放 GOP + B 帧金字塔）、H.264（B 帧金字塔）的每个包都与源 MKV 逐字节一致；DTS 单调且不大于 PTS，跨分段连续。
- **音频直通**：E-AC-3 / AC-3 / AAC / FLAC 逐包一致，时间轴吸附到精确的采样网格。
- **杜比视界**：P5、P8.1、P7 FEL 三种样片的信令都正确。P7 的增强层全部丢弃，RPU 全部转为 profile 8。RPU 改写逐字节对照了 dovi_tool 的测试向量：MEL/FEL→8.1 与参考输出完全一致，705 个 RPU 往返中有 704 个一致；剩下那个是测试素材本身缺少防竞争字节。
- **兼容性**：ffmpeg 作为 HLS 客户端完整解码所有渲染，帧 MD5 与源一致；Chromium MSE 接受输出的 fMP4，缓冲区连续，可播放、可跳转。
- **转码**：DTS / TrueHD / Opus → AC-3 与参考解码逐采样对齐（偏移 0），信噪比约 77 dB；分段接缝处的误差最多是中位误差的 1.3 倍（无爆音）。
- **片名匹配**（模拟 TMDB：搜索结果按热度排、错的那部排在前面）：同名不同年（《沙丘》1984 / 2021，不带年份时取票数多的那部，
  不取更热门的续集）、片名里的年份（《银翼杀手2049》《神奇女侠1984》）、续集号（《玩具总动员3》不认成 4）、中英文名都在文件名里、
  原名是韩文 / 日文（靠英文名或别名表认出）、样片不认、搜不到不拿剧集顶、没有海报时 iTunes 补一张、iTunes 的续集或别的片子不拿来顶、
  TMDB 出错那一项不回也不缓存、剧集按编号取。
- **字幕**：内封 SRT / ASS（含 zlib）、字幕没有 Cues 时的扫描兜底、外挂字幕都正确。乱序请求分段与顺序请求的输出逐字节一致。
- **OpenSubtitles**（模拟接口）：文件哈希与独立实现一致、查询参数规范（排序、小写）、登录一次后带 token；哈希命中的胜过下载量高的
  与机翻的，帧率换算；只有繁体时转成简体；GBK 字幕解码；没找到与配额用完都记下、不重复查；已有简体不查；「中文」实为繁体时改标并让在线简体默认；直连 /api/subs 带上它。
- **在线字幕服务状态**（`/api/subs/status`，模拟接口）：没配是 off、不去问；配了账号问 `/infos/user`（今天还能下几条 / 每天几条、响应多快），
  不带账号名和用户编号；10 分钟内用缓存，「重新检测」1 分钟内最多真问一次；剩 0 是 quota；接口 503 是 error；登录 401 是 auth + reason=login，
  用户名是邮箱时 emailUser=true（用户名去掉前后空格再登录），对方的原因带回来但拿掉了用户名、密码、API Key；同一组错账号 15 分钟内不再登录，
  「重新检测」会真登录一次，改了用户名马上重新检测（缓存键带配置的指纹）；API Key 不对（403）是 reason=key（只有 API Key 时也是）；
  登录时 503 算连不上、429 是 reason=rate；健康页只说「账号登录被拒」；存着的 token 被作废（401）自动重新登录一次、换上新 token 再问，之后一直用新的；只有 API Key 问 `/infos/formats`，剩余次数用最近一次真实下载回报的；真实下载碰到额度用完当场作废缓存、带上恢复时间。
- **在线字幕对齐**：样片里内封英文字幕当参照，在线字幕整体晚 3.2 秒、PAL 加速、中途错开 6.5 秒三种都对回原位（平均差 1 毫秒以内），
  HLS 分段与直连整份都是对齐后的时间；本来对得上的、和片子对不上的原样不动；片子里没有字幕时拿同哈希的英文字幕当参照，
  只多花一次下载；PGS 只有时刻也能当参照。合成的长片（参照与在线字幕各自抖动、拆合、漏译）：45 分钟一集 5 级广告台阶、
  两小时中间多出 38 秒、24 与 23.976 帧之差，都有 97% 以上的字幕回到 0.3 秒以内；别的片子的字幕一律不对齐。
- **剧集**（模拟 Dropbox 目录树 + 模拟 TMDB）：分页列目录；目录名解析（中英名、季、共 N 集、4K / 杜比视界 / 全景声、平台、语言）；
  样片与字幕不算集、同一集留大的版本；Season 子目录各算一季、特别篇与花絮目录不算、混在一个目录里的两季拆开；
  只有英文名的由 TMDB 补中文名，年份取这一季的；10 分钟内不再列目录、不再查 TMDB；「第十集」认成第 10 集；
  一季的中文集名 / 简介（缺的补英文）/ 剧照；`type=tv` 不会被同名电影顶掉；目录不存在回空表。
- **预告片**：IMDb 给直链时照旧用（缓存 6 小时）；IMDb 回 403 时几毫秒内退到 TMDB 的官方 YouTube 预告（挑正式、官方、中文那条），
  之后 30 分钟不再白等 IMDb；缓存；只有片名年份也能找到；查无此片回空。
- **参数集**（由正常 MKV 原地改出的样片：参数集只在码流里 / 没有 `CodecPrivate` / Annex B 帧，HEVC 与 H.264 各三种，
  外加没有 av1C 也没有 Colour 的 AV1）：重建的配置盒带齐参数集，`CODECS` 与标准文件一致，视频逐包一致（Annex B 转回长度前缀后
  与原文件逐字节相同），ffmpeg 完整解码无错误；AV1 仍判为 PQ。凑不齐时报出缺了哪几个；不支持的编码说清是哪种；
  MP4 直连只给带齐参数集的 `hev1` 改名。
- **字幕清洗**：21 条片头片尾的署名 / 声明 / 广告与正片里的网址、引流全部删掉；16 条容易误伤的台词（「加入我们」「淘宝」
  「仅供参考」「未经授权」、邮箱、Mr.Smith、「corrected by the teacher」……）一条不误删；混着广告行的只删那一行；
  ASS 的 Staff 样式整条不要、译注留着；直连 `/api/subs/vtt` 与 HLS 分段同一套。
  c3：SRT 里的 `\h` / `\N` / `{\an8}`（解析、内封文本轨、早先存下的记录三处）；「翻\h译 + 一串名字」「片头推广合作洽谈……请联系……邮箱」
  在片头与正片中间都删；排开的职位、连着的职位行、同时出现的名字；21 条新广告（商务合作、QQ / 微信号、博彩、盗版站、
  躲过滤的网址、YTS……）；32 条容易误伤的台词（「商务合作的事明天再谈」「把你的邮箱给我」「我中了六合彩」「提取码是多少」、
  跨行 / 跨条的 `corrected by the teacher`……）一条不误删；内封文本字幕轨经 HLS 出来没有署名、广告与 `\h`。
- **管线**：并行窗口 1 / 3 / 5 的输出逐字节一致。第 k+1 段从边缘缓存出、不再回源；预取还在半路时来的请求等它写完再出，
  只回源一遍。预取半路断流时，缓存里留下的半截读不到，下一次请求重新取出完整的一段。没有字幕 Cues 的文件，字幕分段直接用
  视频那一遍写好的 VTT（与扫描结果逐字一致）；同一段的视频与字幕同时到时也只读一遍字节。
- **真实 workerd**（`wrangler dev`，按 AVPlayer 的请求时序：主列表 → 二级列表 / 字幕列表 → init → 分段顺序取、字幕同时取）：
  冷启动、缓存命中、上游放慢三种情况下，每一段都与不带缓存的旧版逐字节一致，日志里没有未捕获的异常。

> 测试台不替代真机：App 的改动都在 iPhone、iPhone Duo、iPad 真机上确认（截图、录屏）。如果 P8 片源没有点亮杜比视界，
> 可以在主列表 URL 上加 `?dv=dvh1` 对比一下。
