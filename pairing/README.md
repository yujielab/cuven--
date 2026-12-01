# 光学配对快速登录（Cuven 粒子码 CPC，规范第 2 版）

要登录的设备（网页版、Windows 版，或者 iPhone / iPad 的登录页）显示一团蓝色粒子云。已登录的 iPhone 扫一下、看过确认卡片、面容 ID 批准，那台设备就登进同一个账户。

外观是照 Apple 配对动画复刻的 3D 粒子云（`web/pair.js`、iOS `PairCloud.swift`、Windows `cloud.hlsl`，同一套着色器）。
Apple 的协议拿不到、也不该照搬，所以**编码、解码、协议全是自己的**：码藏在每个粒子的光学深度里（屏幕上的位置决定乘多少），
3D 的云在滚、码钉在屏幕平面上；相机几帧一平均，滚动的结构抹平、码显出来，再用一个小卷积网络（GPU）还原。

```
要登录的设备                          check.cuven.us                       已登录的 iPhone
  POST /pair/open ───────────────▶ 开一团（2 分钟）：id、secret、poll
  画粒子云（id + secret）
  POST /pair/wait（长轮询 ≤ 20 秒）◀─┐                                  主页「光学扫描」→ 相机扫到 (id, secret)
                                    │ ◀───────────────── POST /pair/peek（带设备令牌）
                                    │                     回：哪台设备、在哪里、什么时候、离你近不近 → 确认卡片
                                    │                                     面容 ID / 设备密码
                                    │ ◀───────────────── POST /pair/approve
  回：用户名 + 身份码（iOS 另要一枚设备令牌）◀──┘           账号中心发登录提醒邮件（方式「光学配对」）
```

> 账号中心 `check.cuven.us` 单独部署，**Worker 源码不在这个公开仓库里**。下面「后端接口」只写客户端看得到的那一面。

## 各端的代码，同一份规范

| 位置 | 做什么 |
| --- | --- |
| `pairing/py/` | Python 参考实现：`spec.py`（编码、码场、调制）、`render.py`（训练数据：渲染好的云 × 调制 → 相机；找框）、`model.py`（网络与导出）、`decode.py`（最小二乘解卷 + Viterbi）、`train.py`、`eval.py`、`export_spec.py` |
| `pairing/frames/` | 训练用的背景：浏览器里把 `web/pair.js`（码关掉）在 10 秒循环里渲染 360 帧（`render.mjs` + `harness.html`）→ `convert.py` → `look-frames.npz`（44 MB，不进仓库，要训练时现渲染） |
| `pairing/model/` | `cpc1-spec.json`（所有常数，各端同一份）、`cpc1-vectors.json`（测试向量）、`cpc1.pt`（训练检查点）、`cpc1.json` / `cpc1.bin`（导出的权重） |
| `ios/Cuven/Pairing/` | 显示端 + 扫描端：`PairCodec.swift`（编码、码场、解码器）、`PairNet.swift`（网络，Metal）、`PairCloud.swift`（粒子云，Metal）、`PairScanner.swift`（相机）、`PairService.swift`（后端、设备令牌）、`PairViews.swift`（显示页、扫描页、自检页）、`PairShaders.metal`；资源 `cpc1-spec.json`、`cpc1-vectors.json`、`cpc1.json`、`cpc1.bin`、`pair-density.png` |
| `web/pair.js` | 网页版的显示端：WebGL 粒子云 + `/pair/open → wait` 循环。规范常数内嵌在文件头的 `SPEC` 里，改规范时要一起改；`web/pair-density.png` 是逐帧光学密度校正图 |
| `windows/` | Windows 版的显示端：`src/Cuven.Core/PairCodec.cs`（码纹理，编译时直接嵌入 `pairing/model/cpc1-spec.json`）、`src/Cuven.Core/AccountApi.cs`（`PairLogin`）、`native/shaders/cloud.hlsl`（D3D11 粒子云）。详见 [windows/README.md](../windows/README.md) |

改了规范或重新训练：

1. `cd pairing/py && python3 export_spec.py`（写出 `../model/cpc1-spec.json`、`cpc1-vectors.json`）。
2. 把 `pairing/model/` 下的 `cpc1-spec.json`、`cpc1-vectors.json`、`cpc1.json`、`cpc1.bin` 拷进 `ios/Cuven/Pairing/`。
3. `cpc1-spec.json` 的内容替换 `web/pair.js` 里的 `SPEC`。
4. Windows 直接读 `pairing/model/cpc1-spec.json`，不用拷；改了它会触发 `windows.yml`，核心测试会拿测试向量和网页版的码纹理对照。

## 编码（CPC v1）

- **64 位**：配对编号 24 位 + 密钥 32 位 + CRC-8（多项式 0x07）。
- **卷积码** K = 7，生成多项式 171 / 133（八进制），码率 1/2，补 6 个 0 → 140 码位；交织 `k → (k·53) mod 140`。
- **160 个格子**排在 5 圈上（14 / 22 / 30 / 42 / 52 个，各圈错开一点角度），其中 20 个是导频（`i mod 8 = 3`，LFSR 定的正负），解码时用来找旋转。
  每个格子的位置按编号做一点确定的抖动（不像整齐的表格）。
- **场**：`D(x) = Σ bᵢ·Gᵢ(warp(x))`，每个格子一团 ± 高斯（径向 σ 0.070、切向 σ 是格距的 0.45），先过一个固定的正弦扭曲（丝是弯的，不是一圈圈的环）。
- **调制**：`M = （1 + 0.25·tanh(D/0.30)）×（1 + 0.6·覆盖度²·exp(−(D/0.10)²)）`：正的一侧浓一点（读得出正负），零线上浓一些。
  显示时算成 192² 的网格、存成 8 位纹理（`M / 3`），每个粒子按它在屏幕上的位置取 M，乘到光学深度上。

## 显示（GPU）

- **云本身**（和码无关）：3D 球壳 5.3 万点 + 光晕 1.65 万点 + 12 缕丝各 1500 点（固定的随机数种子，各端粒子一模一样），
  绕斜轴滚动、上下几圈滚得不一样快，几层剪切把壳「折」起来，带一点透视；10 秒一个循环，浓淡（gathering）照录屏拟合。
  `pair-density.png` 是按录屏拟合的逐帧光学密度校正（120 帧，每帧 112²，拼成 1368 × 1140 一张），片元着色器里两帧插值、调每个粒子的光学增益。
  所有运动都在顶点着色器里算，粒子缓冲是静态的。
- **码**：每个粒子的不透明度 `1 − (1 − a)^(增益·M)`，即光学深度 × M。码平面是屏幕平面（y 朝下，和相机拍屏幕的行号同一手性，反过来是镜像、解不出来），
  每秒转 0.05 弧度。眼睛看是云的浓淡有点起伏；相机几帧一平均，滚动的结构就抹平了。
- **码纹理**用稀疏基预先算好（`setCode` 从上百毫秒降到几毫秒，输出逐字节不变），和 `/pair/open` 的往返同时算。
- 画在透明底上（输出预乘：颜色 over 混合、透明度累积），浅色深色页面都对。iOS 用 Metal（`pair_cloud_vertex` / `pair_cloud_fragment`），网页用 WebGL 1，Windows 用 D3D11（点精灵换成实例化四边形）。
- **换码**：离过期不到 8 秒、还没人扫过（`peeked`）时，先开下一团换上去，再取消旧的；过期了还没等到回话就不再画这一团，屏幕上不留死码。

## 解码（扫描端，iOS）

1. 后置相机 1920×1080 BGRA → GPU 裁正中间的正方形、缩成 256²，算「蓝色程度」`clamp((B − R)·1.6)`（白底黑底都适用）。
   相机：优先多摄的虚拟设备，变焦调到第一个切换点（广角；默认的 1× 落在超广角上，云在画面里太小），贴得太近时系统自动换超广角微距；
   连续对焦限定近距离。支持时打开 `isMultitaskingCameraAccessEnabled`：不开的话，iPhone Duo 展开、iPad 分屏 / 多窗口时系统会把相机暂停，扫描框里就是空的。
   相机被暂停、出错时，圆圈下面写明原因。
2. **找框**（v1.1）：减背景（20% 分位 + 0.04）算矩得粗椭圆；24 条射线找亮边的半高点（亚像素）；最小二乘拟合中心 + 2×2 映射，去掉最差 4 个点再拟合；
   除以 `edgeK`（半高处 / 真半径）；最后用极分解去掉映射里的旋转。角度 0 永远对着画面的 x 方向，前后几帧对齐，才能取平均。
3. 极坐标展开 24 × 192（半径 0.10–1.08），每张自己归一，加一个「半径」通道。
4. **最近 16 帧的极坐标图取平均**（`avgFrames`，30 帧每秒时约半秒）：框已经去掉旋转，手机拿稳时前后几帧对齐；云在滚，平均一下滚动的结构抹平、码留下来。
5. **网络**（`PairNet`，约 3.2 万参数）：7 层 3×3 空洞卷积（角向首尾相接、径向补 0）+ ReLU，1×1 + tanh，输出每个点的 `tanh(D/0.35)`。在 Metal 上逐层跑，没有 Metal 时退回 CPU。
   网络输出后，对所有 192 个旋转一起做**最小二乘解卷**（格子模板的 Gram 矩阵 + 0.001 的正则，先求逆），得到 160 个格子的软值。
6. 导频相关度最高的 3 个旋转依次试 Viterbi → CRC；同一个结果连着出现两次才算数。

解码器（模板、Gram 逆、网络权重）第一次打开扫描页时在后台建好，之后一直留着；每帧不再重新分配缓冲。上一帧没算完就丢掉这一帧。
认出一个码以后只停处理、不停相机：后端说没认清就跳过这个码接着扫，不用重开相机。

## 训练

```
cd pairing/frames                         # 先渲染训练用的背景（要 Playwright + Chromium）
node render.mjs frames "{\"times\":$(python3 -c 'print([i*10/360 for i in range(360)])')}"
python3 convert.py frames                 # → look-frames.npz
cd ../py
python3 train.py 4000                     # 从头练（CPU 就够：约 0.5 秒一步）
SEV0=0.4 python3 train.py 4000 ../model/cpc1.pt   # 接着练（SEV0：起始难度）
python3 eval.py ../model/cpc1.pt 40 ../frames/test/*   # 合成画面的解码率 + 浏览器真渲染的带码帧
```

`render.mjs` 从 `/opt/node22/lib/node_modules/playwright` 加载 Playwright（写死的路径，换机器要改），Chromium 用软件 WebGL（SwiftShader）。

训练数据：渲染好的云（码关掉）每帧存覆盖度 c 和每单位覆盖度的蓝色程度 k；随机码的 M 和显示时一样算（192²、8 位、双线性、任意转角），
带码的蓝色程度 = `(1 − (1 − c)^M)·k`（光学深度 × M 时透过率 T 变成 T^M，和着色器严格一致）；连着 4–16 帧平均（`AVG_FRAMES` 的 1/4 到全部）；
再模拟相机（透视 / 倾斜 ≤ 40°、失焦、手抖、曝光、伽马、摩尔纹、反光、噪点）→ 找框 → 极坐标；目标是真位置上的 `tanh(D/0.35)`。
找框的两个标定常数（`kRms`、`edgeK`）也在这团云上现量。

## 后端接口（check.cuven.us）

协议第 2 版（2026-11，「优化光学配对的速度和安全性」），已经部署，对已经发出去的 App 向下兼容。下面是客户端（`PairService.swift`、`web/pair.js`、`AccountApi.cs`）用到的那一面。

| 接口 | 谁调 | 客户端发什么、拿到什么 |
| --- | --- | --- |
| `POST /pair/open {device, want_device?}` | 要登录的设备 | 回 `{id, secret, poll, ttl, exp}`（`ttl` 秒，缺省按 120；`exp` 是后端时钟的毫秒，用来对钟）；另有一个空的 `code`，留给老版 iOS。只有 iOS 带 `want_device: true` |
| `POST /pair/wait {id, poll, wait, device?}` | 要登录的设备 | 长轮询，`wait` 最多 20000 毫秒。`status`：`open`（带最新的 `exp` 和 `peeked`：有人扫到了没有）/ `approved`（用户名、邮箱、身份码；iOS 带 `device: true` 时另给设备令牌）/ `expired` / `cancelled` / `done`（已批准但这台没收到结果） |
| `POST /pair/cancel {id, poll}` | 要登录的设备 | 关掉这一团（换码、离开页面时） |
| `POST /pair/peek {id, secret, device, username, caps: ['near']}` | 扫描端 | 回 `who`（设备名、大概位置、IP 前几段、那边的当地时间）、`near: {level, org, country}`（`same_network` / `same_country` / `foreign` / `unknown`）、`age`（开了多久）。有人扫过，这一团的有效期会延长 |
| `POST /pair/approve {同上, ack?}` | 扫描端 | 面容 ID 之后批准，回 `{ok, username}`。`near` 是 `foreign` 时要带 `ack: 'far'`，不然回 `far` |

扫描端处理的错误码：

- `not_found`：编号不存在或密钥不对（两者回一样的），多半是误读。不报错，跳过这个码接着扫；同一个码一直在画面里才提示「让那台设备换一团」。
- `expired`：真有这一团，但过期、取消或用过了。显示端会换一团，接着扫。
- `bad_device` / `device_mismatch`：设备令牌作废、过期，或不是现在登录的这个账户的。扔掉令牌，先验证一次身份（密码或邮箱验证码，带 `device: true` 领一枚新的）。
- `far`：后端比出来不在同一个国家或地区。确认卡片换成红色提示，要再点一次「它就在我面前，仍然登录」。

**设备令牌**（`d1.<用户名 base64url>.<编号>.<到期>.<签名>`）只有扫描端 iPhone 用，存在钥匙串里。
客户端从令牌里读出账户名：和现在登录的账户对不上就扔掉（登录、换账户、退出登录、扫描前都会核对），peek / approve 时带上 `username`。
网页版和 Windows 版不领也不存：网页开机和退出时删掉旧的 `cuven_pair_device`，Windows 开机删掉旧的 `device.bin`。

**6 位数字那条路已经关了**：现在只能扫粒子云。

## 入口

- **网页版**：登录框一打开就是粒子云（浏览器画不了、带着重设授权、或调用方要密码时除外），下面「使用账户密码登录」切到密码页；批准后自动登录。
  `/pair/open` 和下载 `pair.js`、建 WebGL 同时进行。标签页切到后台时这一团先收起，回来再开新的。
- **Windows 版**：一打开就是粒子云「用 iPhone 扫描登录」，下面「使用账户密码登录」。
- **iOS 显示端**：登录落地页上「使用光学配对登录」打开粒子云；账号密码登录页上「用 iPhone 扫描登录」也能打开。演示模式不画云。
- **iOS 扫描端**：主页「主页」大字右边的「光学扫描」圆钮（登录了、不是演示数据时才有）→ 相机 →
  确认卡片（哪台设备、在哪里、什么时候；同一网络时一行绿字「和你在同一个网络」；不在同一个国家或地区时一条红色提示，要多点一次）→ 面容 ID / 设备密码 → 批准。
  没设设备密码的手机不能批准。账户页里登录方式显示「光学配对」。
- **自检**：Debug 构建带 `-CuvenPairLab YES` 启动，打开自检页（编码对照测试向量、Viterbi、离屏用 Metal 连画 40 帧云，再用 GPU 网络解出来）。
  UI 测试 `DuoUnfoldedTests.testPairLab` 截图 `duo-3s-pair-lab`，只在手动运行 `ios-preview.yml` 时跑（推送不自动截图）。
  Windows 的 CI 用 WARP 画 48 帧粒子云存成 PNG，`eval.py` 能解。

## 现状与限制

- **浏览器真渲染的带码云**（`web/pair.js` 原样，600² 画布、正对，当成相机画面，`eval.py` 的第二部分）：6 个随机码、每个连着 40 帧，
  按扫描端的做法每帧取最近 16 帧平均：6 个码全都解得出来，窗口成功率 134 / 150（89%）；单帧几乎解不出（11 / 240），码比云自己滚动的结构弱，要靠平均。
- **合成相机画面**（同一套云 × 随机码，再加透视、失焦、曝光、噪点、摩尔纹、反光；60 个随机码）：

  | 相机条件（训练用的难度） | 单帧 | 16 帧平均 |
  | --- | --- | --- |
  | 0.5（正常拿着对准） | 35% | 50% |
  | 0.75（斜一些、糊一些） | 17% | 33% |
  | 1.0（斜 40°、失焦、手抖、反光都拉满） | 12% | 20% |

  云在取景框里大一些（半径 85–115 像素）也差不多（0.5 档 57%），瓶颈是相机的模糊、曝光、噪点叠在一个弱信号上。
  扫描时每帧都用最近 16 帧再试一次，同一个结果连着两次就算数，所以单次 50% 一般几秒内能读出来；很斜、很糊时会慢。
- 码的强度是外观和好不好扫的取舍：α 0.25 / β 0.6 时看上去和原版复刻几乎一样；α 0.40 / β 0.8 信号强 60%，但能看出一个不动的星形花纹。现在用前者。
- 误读：CRC-8 挡不住所有乱码（大约 1/256 能过），所以同一个结果要连着出现两次才算数。乱码的编号多半不存在，后端回 `not_found`，扫描端跳过它接着扫。
- **真机**：已经在真机上用过，按真机上的问题修过两处：iPhone Duo 展开时相机被系统暂停；换过账户后，扫码批准出去的还是最早那个账户。
  但真机上的解码率和要扫多久没有系统地量过，上面的数都来自浏览器渲染帧和合成画面。真机上难扫的话，拍几段视频回来接着练，或者调高码的强度。
- 扫描端只有 iOS；网页版和 Windows 版只能显示。
