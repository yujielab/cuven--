# Cuven Transfer Worker（transfer.cuven.us）

当前版本 **936**（版本号 `Cuven Bangkok 936 / (S)`）。线上跑的是哪一版，浏览器打开 `https://transfer.cuven.us/version` 就能看到，不经过页面脚本。

PikPak → Dropbox 的传输面板，加上给[请求添加 Worker](../request/README.md) 用的服务端接口。代码见 [`worker.js`](worker.js)。

- 单文件：Cloudflare 面板 → Workers → 创建 → 粘贴 `worker.js` → 部署。不需要 wrangler.toml、Durable Object 迁移或 D1。912 起可以绑一个 KV（`CFG`），让账户控制台编辑传输设置（见「传输设置（912）」）；不绑照旧只读变量。
- 面板（`GET /`）在浏览器里通过 Worker 调 VPS 上的 rclone rc（`POST /api/rc`），负责部署、传输、配置。913 起面板要登录：从账户控制台 › 服务 › 传输 点「打开原面板」进来（见「面板登录（913）」）。
- 请求添加用 `/api/link/*`，在服务端自己调 rclone，没人开着面板也能把一部片走完。
- 每个版本改了什么，写在 `worker.js` 开头的注释里（v4 → v11.48 是面板，826s → 906 是面板的后续轮次，907 → 911 是 `/api/link/*`）。

## 路由

| 路由 | 做什么 |
| --- | --- |
| `GET /` | 面板（要登录，没登录是一页「请从账户控制台打开」）。转移：PikPak（WebDAV）→ Dropbox，并行参数在「转移能效设置」里手动调，速度太低自动暂停。配置：Remote、自动分类（落点攒够体量后把散件电影搬进 `ram`、剧集文件夹搬进 `ram2`）。诊断：部署并检查（一键 / 手动分步装 rclone rcd、建 Swap、写 systemd 单元）、诊断工具（体检和自修复）、文件夹名智能处理、完整性检查、Torrent 转磁力后建 PikPak 云下载。可以装到主屏（PWA） |
| `GET /auth?t=…` | 用账户控制台签的通行证登录：发 12 小时的会话 cookie，跳回 `/` |
| `GET /logout` | 退出（清掉会话 cookie） |
| `GET /version`（或 `/v`） | 纯文本：版本号和页面字节数（不用登录） |
| `GET /rc-worker.js` | 面板的采集线程（网络往返、JSON 解析、IndexedDB） |
| `GET /app.webmanifest`、`/icon-*.png` | PWA 的 manifest 和图标（图标随 Worker 走，不外挂图床） |
| `POST /api/rc` | 要登录。浏览器 → Worker → VPS 的 rclone rc 代理；连哪台、用什么账号密码由服务器按传输设置定。接口白名单（`RC_WHITELIST`）、参数闸（`backend/command` 只放行 `addurl`）、端口白名单，并挡掉内网 / 云元数据地址 |
| `POST /api/dropbox/token` | 要登录。Dropbox 授权码换 rclone 用的 token |
| `POST /api/link/*` | 给请求添加的服务端接口，见下面 |

## 变量

| 变量 | 类型 | 默认 | 用途 |
| --- | --- | --- | --- |
| `LINK_KEY` | 密钥 | — | `/api/link/*` 的口令（请求头 `x-cuven-link`），和请求添加 Worker 填同一串。不配，这组接口就整组关着，面板也登录不了。913 起面板的通行证和会话 cookie 也用它签 |
| `VPS_PASS` | 密钥 | — | VPS 上 rclone rcd 的密码（`/api/link/*` 和面板都用；控制台「传输」设置里填了就用那个） |
| `VPS_HOST` | 文本 | `vps2.cuven.us` | VPS 地址 |
| `VPS_PORT` | 文本 | `8080` | 必须是 Worker 允许出站的 HTTP 端口：80 / 8080 / 8880 / 2052 / 2082 / 2086 / 2095 |
| `VPS_USER` | 文本 | `admin` | rclone rcd 用户名 |
| `VPS_ALT` | 文本 | 空 | 同一台 VPS 的备用入口：不走 Cloudflare 代理的灰云子域名，或者 IP。主入口回 52x 时，重试轮流走它 |
| `RC_WEBDAV` | 文本 | `webdav:` | 传输的来源（PikPak 的 WebDAV） |
| `RC_PIKPAK` | 文本 | `pikpak:` | rclone 原生 PikPak 后端：整理、改名、删除、核对 |
| `RC_DROPBOX` | 文本 | `dropbox:` | 传输的目标 |
| `AUTO_DIR` | 文本 | `auto` | 两边都用这个文件夹 |
| `RC_DROPBOX_MORE` | 文本 | 空 | 915：更多 Dropbox 目标，「名字:」用逗号隔开（比如 `dropbox2:,dropbox3:`）。见「多个 Dropbox 目标（915）」 |
| `AUTO_TV_DIR` | 文本 | `ram2` | 剧集区：`auto` 下面放剧集的那一层（PikPak、Dropbox 两边一样）。只能是一层名字 |

913 起代码和页面里都没有 rclone 的用户名和密码了：面板的 `/api/rc` 也在服务器端用传输设置（控制台填的，或者 `VPS_USER` / `VPS_PASS`）。

## 传输设置（912）

用户要求「允许编辑和填写传输系统设置」：账户控制台「服务 › 传输」里能改 `/api/link/*` 用的那些设置，不用再去 Cloudflare 后台改变量。

- 存在 KV 绑定 `CFG` 的 `tf:cfg` 里，有哪项就盖过同名变量：地址 `VPS_HOST`、备用入口 `VPS_ALT`、端口 `VPS_PORT`、用户名 `VPS_USER`、密码 `VPS_PASS`、
  三个远端 `RC_WEBDAV` / `RC_PIKPAK` / `RC_DROPBOX`、落点 `AUTO_DIR`、剧集区 `AUTO_TV_DIR`。没存的照旧读变量、再用默认值。
- 密码用 `LINK_KEY` 派生的密钥 AES-GCM 加密存；回包只说设没设。换了 `LINK_KEY` 解不开：当没设、回到 `VPS_PASS`。
- 每个 isolate 30 秒读一次 KV（`/api/link/*` 一进门读），改了最多 30 秒生效。
- `POST /api/link/config`：`{}` 看现在的设置（每项写着来源 `console` / `env` / `default`）；`{ set: {...} }` 逐项校验后存、马上用新设置连一次 rclone（回 `ping`）；
  `{ reset: true }` 清掉、回到变量。没绑 `CFG` 时改不了（409）。地址不许是内网 / 保留地址，端口只能是 Worker 能出站的那几个，远端要写成「名字:」，剧集区只能是一层名字。
- `POST /api/link/stats`：rclone 的 `core/stats` 和 `job/list`，控制台看实时速度、作业列表用（用这里的设置连 VPS，控制台不用知道 VPS 密码）。
- 913 起面板（`/api/rc`）也用这里的设置：地址、端口、用户名、密码都以这里为准。

## 面板登录（913）

912 以前面板谁都能打开，页面里写着 rclone 的密码，`/api/rc` 不用登录就能让 VPS 上的 rclone 动 Dropbox / PikPak 里的文件。913 改成：

**必须先做的一件事（只能你来）：换 rclone 的密码。** 旧密码在公开仓库的历史里、在 912 以前的页面里，已经公开了。
1. 在 VPS 上换：面板「诊断 › 诊断与自修复」里「认证失败（按新密码重写服务）」那条命令，或者手动改 `/etc/systemd/system/cuven-panel.service` 里的 `--rc-pass=`，然后
   `systemctl daemon-reload; systemctl restart cuven-panel`。913 的部署命令会在 VPS 上现场问用户名和密码，命令里不带密码。
2. 到账户控制台 › 服务 › 传输，把新密码填进设置里的「密码」，保存。保存时会马上用新密码连一次 rclone，「连上了」就好了。
   （没绑 KV 的话改 Worker 变量 `VPS_PASS`。）别的 isolate 最多 30 秒后用上新密码；这 30 秒里碰上 401，会自己重读一次设置再试。

**登录怎么走**
1. 账户控制台签一张通行证，打开 `https://transfer.cuven.us/auth?t=<通行证>`。
2. 通行证对：设会话 cookie `tf_s`（12 小时；`HttpOnly`、`Secure`、`SameSite=Strict`、`Path=/`），302 回 `/`。
   不对：一页说明（过期 / 用过了 / 不对），响应头 `x-cuven-auth` 是 `expired` / `used` / `sig` / `format`。
3. 没登录打开 `/`：一页「请从账户控制台打开」（401）。`/api/rc`、`/api/dropbox/token` 没登录回 401 `{ error, login: 1 }`；
   带了 `Origin` 又不是 `https://transfer.cuven.us` 的回 403。
4. `/logout` 清掉 cookie。换了 `LINK_KEY`，所有通行证和会话一起作废。

**通行证格式**（控制台按这个签）

```
t = base64url(JSON) + "." + base64url(HMAC-SHA256(key = LINK_KEY, data = 前半段那串字符))
JSON = { "exp": <毫秒时间戳，现在 + 最多 5 分钟>, "sub": "<谁，可选，最多 128 字>", "n": "<随机数，8–128 个 A-Z a-z 0-9 _ ->" }
```

- base64url 不带 `=`。HMAC 的输入是前半段的 base64url 字符串本身（不是解码后的 JSON）。
- `exp` 离现在超过 6 分钟（5 分钟 + 1 分钟时钟误差）的不认；过了 `exp` 的不认。
- 一次性：绑了 KV（`CFG`）就把用过的 `n` 记 10 分钟（`tf:n:<n>`），同一张第二次用回「已经用过了」。没绑 KV 只靠 5 分钟过期。
  KV 是最终一致的：两个不同地方几乎同时用同一张，可能都放过去——所以过期时间也要短。
- 控制台的例子（Workers 里）：

```js
const b64u = u8 => btoa(String.fromCharCode(...u8)).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
const head = b64u(new TextEncoder().encode(JSON.stringify({ exp: Date.now() + 5 * 60 * 1000, sub: 'owner', n: crypto.randomUUID().replace(/-/g, '') })));
const key = await crypto.subtle.importKey('raw', new TextEncoder().encode(env.LINK_KEY), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
const t = head + '.' + b64u(new Uint8Array(await crypto.subtle.sign('HMAC', key, new TextEncoder().encode(head))));
// 「打开原面板」：window.open('https://transfer.cuven.us/auth?t=' + encodeURIComponent(t))
```

会话 cookie 同样用 `LINK_KEY` 签，签之前在前半段前面加 `sess.`，内容多一个 `k: 's'`——通行证拿来当 cookie 用不了，反过来也一样。

**面板连 VPS**：浏览器只说想连哪个地址（不填 = 设置里那台），账号密码由服务器填。不是设置里的地址（主入口或备用入口）一律拒，密码不会被带去别的机器。
要换机器，到控制台「传输」设置里改「VPS 地址」。

## 换 PikPak 账号、网盘容量（913）

控制台换了 PikPak 账号以后，rclone 的 `webdav:` 跟着换了，原生 `pikpak:` 远端还登在旧账号上，整理 / 核对一直报 `directory not found`。两个接口（都只认 `x-cuven-link`，不用面板登录）：

- `POST /api/link/pikpak-auth { user, pass }`：换 / 重新登录 PikPak 账号，925 起分步走，见「换 PikPak 账号（925）」。
- `POST /api/link/pikpak-check {}`：两边各 `operations/stat` 一次 auto，回 `{ pikpak: { ok, exists, id } , webdav: { ok, exists }, auto }`（看不到时有 `error`）。
  远端整个没了（机器重装过）也回 `exists: 0`，另带 `missing: 1`（935）：账户控制台存着账号的，看见以后自己推过来，`pikpak:` 就建回来了。
  控制台拿 `pikpak.id` 和请求添加 `/admin/api/pk` 回的 `auto.id` 比，不一样就推一次 `pikpak-auth`。
- `POST /api/link/about {}`：两边网盘的容量（`operations/about`，两边同时问、各 30 秒），回 `{ dropbox: { ok, total, used, free, trashed }, pikpak: {...} }`，单位字节，网盘没回的项是 `null`；问不到的那边是 `{ ok: 0, error }`。控制台拿它做容量预测。

## 深色（932）

面板跟着系统走深浅，切换时当场换。颜色都是样式表开头的变量，浅色的值就是原来那些；深色只在样式表末尾的 `@media (prefers-color-scheme:dark)` 里改变量，加颜色时两边都要给。流向图、进度条、内存环的颜色写在脚本里，用 `onScheme` 定。`mobile.mjs` 逐个字量对比度：正文 4.5，大字和图标 3。

## 给已有的 Dropbox 重新授权（932）

「配置」页列表里，Dropbox 那一行的圆圈箭头。App Key / Secret 用原来存着的，只要去授权页拿一个授权码。以前要先删再建，换到一半断了网，那个远端就没了。

1. **准备**：授权码换成新令牌，照原来的设置建一个临时远端 `cuven-dbx-<编号>`，用它读一次根目录。
2. **看有没有作业在用**：有就停在这里，选「停掉再换」或者「传完再换」。等的时候这个 Dropbox 不开新的传输（回 503 `switching`）；页面要开着，关掉一分钟后照常开新的。不能边传边换：在传的作业续期时会把旧令牌写回设置里。
3. **替换**：一次 `config/update` 只改令牌、App Key / Secret、`impersonate`、`root_namespace`，名字和别的设置不动。再用原来的名字读一次，读不了就换回旧的。
4. 删掉临时的。没删掉的，下次打开面板时清。

哪一步没成都会说是哪一步，原来的不动。手机半路断网，服务器照样做完，页面连上以后接着问。锁住的 `dropbox2` 不能换。

接口是 `/api/link/dropbox-auth`（`ping` 的 `caps` 里有 `reauth`）：先 `{ remote, start: 1 }` 拿编号，再 `{ remote, id, code }`；回 `state`：`done` / `inuse` / `waiting` / `ready`（VPS 没回应，用同一个编号再问）/ `failed`（`at` 是哪一步）。之后可以带 `stop: 1`、`wait: 1`、`cancel: 1`。KV 里只记编号、名字和走到哪一步，没有令牌。

## 让片库读这个 Dropbox 的 `/auto`（934）

传输换了 Dropbox 账号，新片都进了新号的 `/auto`；片库读的还是它自己那个号，App 里看不到（2026-12-22）。

- `dbxtest` 每个目标多回 `acct`：这个 Dropbox 账号的编号，和片库的算法一样（`dbx-` 加上 `acct|<account_id>` 的 SHA-1 前 10 位），看不出是谁。控制台拿它和片库读 `/auto` 的那个账号比。
- `POST /api/link/dbxlib { key, by }`：把第一个 Dropbox 目标的登录交给片库，片库从那以后在这个号里读 `/auto`。要片库 v25.36 起（v25.35 认不出整个团队的令牌）；`ping` 的 `caps` 里有 `dbxlib`。
  1. `config/get` 读出 App Key / Secret 和令牌里的 `refresh_token`。团队令牌再带上那位成员的邮箱（`impersonate`，没补的先补上）。
  2. 直接 `POST` 给片库的 `/api/admin/lib/accounts`，带 `auto: true`。`key` 是片库的 `OS_ADMIN_TOKEN`，调用方每次带来，只放进这一次的请求头。
  3. 片库认出来的账号和自己算的是同一个才算接上，回 `{ ok: 1, id, team }`。
- 没接上回 `{ ok: 0, error }`（HTTP 照样 200，口令不像样的 400），`error` 说原因和去哪儿点：缺 `refresh_token` 或 App Key / Secret、授权被收回了（都是到「配置」页重新授权）、App 少了权限、正在换授权、落点不是 `auto`、连不上、口令不对、片库还是旧版。再叫一次就是重来，叫几次都一样。
- 令牌看着没过期、Dropbox 却不认（授权被收回了，或者 VPS 的钟不准）：当场续一个再问，`dbxtest` 也一样。Dropbox 自己出错、限流（5xx、429）只说「过几分钟再试」，不叫人重新授权。
- 登录、令牌、邮箱、`key` 不进回包、日志、KV 和最近的错误。片库的地址写死在 Worker 里，请求里给的不认，也不跟着跳转。Dropbox、rclone、片库的原话先把这几样打掉再带回来；`config/get` 出错时 rclone 的原话不要（那一份设置里有登录）。面板（浏览器）用不了这个接口。

## 还在更新的季怎么改名（930）

片库把 `[Full-36]` 读成「一共 36 集」，不够就算缺集，可能自动删掉。所以还在更新的季不写 `[Full-N]`：

| 原名里写着 | 发布名里写 |
|---|---|
| 更新至 08 集、共 36 集 | `[Up-8of36]` |
| 更新至 08 集，没写一共几集 | `[Up-8]` |
| 连载中 / 更新中 / 未完结 / ongoing，共 36 集 | `[Up-of36]` |
| 连载中，别的都没写 | `[Updating]` |
| 更新至 36 集、共 36 集 | `[Full-36]`（更到头了就是齐的） |

- 文件夹名里不能有斜杠，所以不是 `[Up-8/36]`。这几种写法片库都读成「没写一共几集」，自动清理不碰。
- 名字写着还在更新、又写了一共几集的，改名时数一遍文件：一集不缺就写 `[Full-36]`，没齐或者列不出来就写 `[Up-…]`。`/api/link/check` 也一样：齐了回 `ok`、`ongoing: false`，没齐回 `skip`，不说它缺集。
- 已经传到 Dropbox 的文件夹不会自己改名。

## 换 PikPak 账号（925）

控制台要能自己换备用账号，所以随时可能换、没人看着。`POST /api/link/pikpak-auth { user, pass, force?, mkauto?, webdavUser?, webdavPass? }`：

1. **登录**：新账号先登在临时远端 `cuven-pikpak-next` 上。登不上：旧账号、正在传的作业都没动过（`kept: 1`）。
2. **试**：登上的是不是这个账号；从 `auto` 里挑最小的文件读最多 2 MB。流量也用完了、要人机验证的不换（`force: 1` 照换）。`mkauto: 1`：没有 `auto` 就建一个。
3. **停**：停掉所有在跑的作业，等它们真的停下（同一个账号重新登录的不用停）。停不下来回 409 `waiting`，再问一次接着等；过了 10 分钟再问还没停就作废（问的时候已经停了的照样换完，929）。半小时没人问过的直接作废。
4. **换**：旧的先抄一份备份（留在 VPS 的 rclone 里，不进 KV），再重建 `pikpak:`。`config/create` 会先删掉同名的整段，旧令牌、`root_folder_id`、设备号跟着清掉；回收站、分块这些不属于账号的选项留着。换完读不了就用备份退回去（`restored: 1`）。

从第 3 步到换完以后 3 分钟（928：请求添加一分钟才看一次，换得快的话一次都碰不上），`copy`、改名、删除、核对回 503 `{ code: 'switching', retry: 1 }`。一次调用最多约 55 秒，做不完回 202；`POST /api/link/pikpak-auth-status { id? }` 每问一次接着往下做，一律回 200，看 `state`。做到一半没人问就停在那儿，927 起别的接口会顺手接着做。

| `state` | HTTP（`pikpak-auth`） | 意思 |
| --- | --- | --- |
| `done` | 200 | 换好了。`ok: 0` = 换好了但没有 `auto` 文件夹 |
| `switching` | 202 | 在换，`step`、`error`（一句人话）说到哪一步 |
| `waiting` | 409 | `code: 'busy'`，`waiting: [...]` 是还没停下来的 |
| `failed` | 422 / 502 | `code`：`auth`（账号密码不对）、`pk_verify`（要人机验证）、`pk_busy`（登录太频繁）、`pk_traffic`（新账号流量也用完了，带 `used` / `limit`）、`busy`（停不下来）、`other`；只有 `other` 是 502 |

都带：`id`、`step`、`ms`、`remote`、`account: { user（打码）, uid（账号编号的散列，同一个账号每次一样）, match（换完再核对一次对不对得上）, same（和原来是同一个） }`、`probe: { ok, bytes, code? }`（`ok: null` = 没有文件可试）。
`done` 另有 `autoId`、`clean`（旧的 `root_folder_id` 清掉了）、`webdav`、`source`，见下面。正在换别的账号时回 409 `code: 'switching'`。密码、令牌、完整账号不进回包、不进 KV、不进错误记录。

**`webdav:` 是另一个远端（926、927）**：它有自己的用户名和密码，`pikpak-auth` 换的是原生的 `pikpak:`，传输默认却从 `webdav:` 拿。所以换了账号以后默认来源先切到 `pikpak:`，认出 WebDAV 是同一个账号再自己切回去：

- **怎么认**：在 `pikpak:` 的根目录（不在 `auto` 里）建一个随机名字的空文件夹 `cuven-check-…`，从 `webdav:` 看得见 = 同一个账号，删掉、切回。WebDAV 列表有缓存，没看见先不下结论（`webdavIs: 'checking'`），每 2 分钟看一次；半小时还看不见 = 不是同一个（`'other'`）。之后 WebDAV 换了用户名、或者过了一天，再从头认一次。
- 走原生的时候，`copy` / `batch-copy` 不带 `from` 也用 `pikpak:`、按大小认，回包 `from: 'pikpak'`；`verify` 带 `src: 'webdav'` 也改看原生。**调用方不用改 `config`。**
- 给了 `webdavUser` / `webdavPass`（PikPak 给 WebDAV 单独生成的一对）：先放在临时远端上试，连得上就换进 `webdav:`（网址这些照旧），再照上面认；连不上就不动，原因在 `webdav.error`。
- 回包 `webdav: { ok, same: 1 / 0 / null（还在认）, user（打码）, uid, rebuilt?, error? }`，`source: 'webdav' / 'pikpak'` 是现在默认从哪边拿，`sourceWhy` 说为什么；`ping`、`pikpak-check` 也带 `source`、`webdavIs`。

**没人接着问也做得完（927）**：没有定时任务。`ping`、`about`、`now`、`health`、`stats`、`jobs`、`copy` 这些平常几分钟就有人调的接口，答完以后在后台接着做一步（`linkTend`，`waitUntil` 最多 25 秒，同一时间只有一个在做）。`pikpak-auth-status` 照样可以问，问得勤换得快。`ping` 的 `caps` 有 `'tend'`。

**密码**：rclone 的 `job/status` 不带输入参数，日志只有 DEBUG 级别（`-vv`）才写参数，部署命令用的是 INFO（查的是 1.71 的源码；`job/status` 一直看到最新版）。同步调用出错时回包里有原样的参数，读的时候就丢掉。**别把 VPS 上的 rclone 开成 `-vv` 再换账号。**

**人机验证（926）**：原生接口回 `captcha_invalid` 这类，`code: 'pk_verify'`，和流量用完一样：在跑的作业收尾后停掉，半小时内不再用原生接口开作业（连目录都不列），`pikpak-probe` 探通了当场放开；`ping` 的 `waits.pikpak.code` 是 `pk_verify`。

## 没人盯着的时候（925）

| 会坏的 | 现在怎么处理 |
| --- | --- |
| rclone 崩溃、被系统杀 | systemd `Restart=always`；925 的部署命令再加 `StartLimitIntervalSec=0`（反复崩也一直拉）、`OOMScoreAdjust=500`（内存不够先杀它，不杀 sshd） |
| 内存 | 按内存收并发（924）；925 起开作业时、自查时远程设内存软上限（机器的六成），高过 80% 顺手回收一次；部署命令里也写 `GOMEMLIMIT` |
| 磁盘 | 传输不落盘，会长的只有 `/root/panel*.log`（部署命令写死了 `--log-file`，不走 journald）。925 的部署命令带 logrotate（20 MB、留 2 份）；**已经装好的机器**在面板「诊断与自修复 › 日志自动截断」里跑一次。远程做不了：日志文件是 rclone 启动时打开的，rc 改不了路径、也没有清空的接口；日志级别能远程改（`options/set` 的 `main.LogLevel`，当场生效，rclone 重启后回到启动参数那一级），但那是少记日志，出了事没处查，不自动做，要不要由站长定。933 起自查把 `panel` 开头的日志全算上（rclone 1.71.0 – 1.72.0 没设上限也会每 100 MB 切一份、旧的不删），算出一天长多少、多久写满；半年以上才写满的不叫人 |
| 机器重启 | 服务 `enable` 了，Swap 写进 fstab，会自己起来 |
| 机器重装、换了一台 | 装回 rclone 就连得上，网盘的登录却没了，什么都传不动。935 起自查说出来少了哪几个、去哪儿建（`remote_missing`）；怎么从头建一台见「机器重装了、换了一台」 |
| 证书 | Worker 走 HTTP 连 rclone，VPS 上没有证书，不会到期 |

- `POST /api/link/health`：一次看完，回 `{ ok, version, up（秒）, starts（24 小时启动次数）, busy, disk: { total, free }, log: { bytes, files, rotate（自动截断装没装）, level, perDay, days（多久写满）}, mem: { total, rclone, pct, hot }, load, did: [自己处理了什么], todo: [{ code, say }], missing?: ['pikpak:', …] }`。
  `todo` 空 = 不用管；`code`：`disk`、`log`、`debug`（日志开着 DEBUG）、`restarts`、`remote_missing`（传输要用的远端 VPS 上没有，`missing` 里是哪几个；没问到名单的不下结论）、`vps_down`。连不上回 5xx + `vps_down`。后台一小时问一次就够，`starts` 靠它攒。
- `POST /api/link/restart { force? }`：让 rclone 退出、由 systemd 拉起，等它回来再答。有东西在传回 409；这边从不自己重启（没用 systemd 装的话，退出了没人拉）。
- `POST /api/link/now`：在跑的作业各在传什么。`stop` 多收 `{ group }`（老 rclone 问不出作业号）。

## 面板「正在进行」（925）

面板放在「转移」页最上面，打开就看得到在传什么、各网盘剩多少；停一个、全停、重新登录 PikPak 都是两下。换了手机也不用先填地址：服务器说是哪台就连哪台。
它走 `POST /api/panel { op, body }`：要登录的会话、同源；`op` 只有 `now`、`about`、`stop`、`stopall`、`pikpak-auth`、`pikpak-auth-status`、`health`，口令由服务器补上，不进浏览器。

## 多个 Dropbox 目标（915）

用户要求「允许设置多个 dropbox 以提供更多空间」。只改传输链路：片库、播放不动。

- **设置**：传输设置多一项「更多 Dropbox 目标」（键名 `more`），存在 `tf:cfg`，没存就读变量 `RC_DROPBOX_MORE`。主目标还是 `dropbox`。
  - `POST /api/link/config { set: { more: ['dropbox2:', 'dropbox3:'] } }`，也收逗号隔开的字符串。每个要写成「名字:」，最多 8 个，重复的去掉。`''` 或 `[]` 是清空，`reset` 也清掉。
  - 存之前用 `config/listremotes` 核对 rclone 里有没有这些远端：没有的回 400 `{ error, missing: [...] }`，不存；核对不了也不存。
  - 新的远端在面板「配置 › Remote 设置 › 新建 › Dropbox」里授权建好。
  - 看设置时回 `config.more` 数组，`src.more` 写着从哪来。
- **`dst`**：每个 `/api/link/*` 都收可选的 `dst`，这一次写 / 看哪个 Dropbox。必须是主目标或「更多」里的一个，不然回 400。不给 = 主目标，老调用方完全不变。
  - 用到 Dropbox 的地方都跟着 `dst` 走：`copy`（含先建目录）、`batch-copy`（含建目录）、`verify`、`batch-verify`、`exists`。
  - 统计组、`retry: 1` 接上、`linkTuned` 的 `chunk_size=16Mi,batch_mode=sync` 都照旧套在 `dst` 上。
  - 同一个 `key` 的批量（`tjb/<key>`）不看 `dst`：请求添加同一批要一直用同一个 `dst`。
- **`about`**：多回 `dropboxes: [{ remote, ok, total, used, free, trashed, error? }]`，每个目标一项、主目标在第一个，各问各的、同时发、各 30 秒。`dropbox` 字段还是主目标。
- **`ping`**：`caps` 多一个 `'dst'`，多回 `dsts`（主目标在第一个）。

## Dropbox 团队令牌（921）

用户要求「兼容新 Dropbox 授权用的是整个 Business 团队的令牌」。

App Console 里勾了 team 开头的权限（`team_data.member`、`members.read` 这类），授权出来的令牌是**整个团队的**。拿它直接读写文件、问用量，Dropbox 一律拒：
`This API function operates on a single Dropbox account, but the OAuth 2 access token you provided is for an entire Dropbox Business team`。

rclone 的 dropbox 远端有一项 `impersonate`（团队成员的邮箱）：rclone 用 `members.read` 把邮箱换成成员 ID，之后每个请求带 `Dropbox-API-Select-User`，以这个成员的身份读写（要 `team_data.member`）。传输替它把邮箱找出来：

1. 先问 `team/token/get_authenticated_admin`（要 `team_info.read`）：授权的那位管理员。
2. 没勾 `team_info.read` 就列成员（`team/members/list`，要 `members.read`）：只有一个在用的成员、或者只有一位管理员，就用它；不止一位管理员就报错，要求勾上 `team_info.read`。
3. 照 rclone 的路验一遍：`team/members/get_info_v2` 拿邮箱换成员（`members.read`），再以成员身份问一次 `users/get_space_usage`（`team_data.member`、`account_info.read`）。哪一步缺权限，就说缺哪个、去 App Console 哪里勾。

用在两个地方：

- **面板「添加 Dropbox」**：`/api/dropbox/token` 换到的令牌带 `team_id`、没有 `account_id`，就是团队令牌。认出管理员后回 `impersonate`，面板建远端时带上它，提示「团队账号，以授权的管理员身份读写」。认不出、缺权限就回 400 `{ error, team: 1 }`，不给令牌、不建远端（建出来也用不了）。
- **已经建好的远端**（921 以前用团队令牌建的，没设 `impersonate`）：`/api/link/about` 问某个 Dropbox 目标碰上这条错，就自己补上：
  - `config/get` 读出远端的令牌，过期了用 `refresh_token` 续一个（不写回，rclone 自己会续）；
  - 按上面三步找出邮箱、验权限；
  - `config/update { name, parameters: { impersonate }, opt: { nonInteractive: true } }`，再 `fscache/clear`；
  - 然后再问一次。那一项多一个 `team: 1`。补不上时是 `{ ok: 0, team: 1, error: '团队令牌：…' }`，控制台照常把原因列在空间卡上。
  - 同一个远端 10 分钟最多试一次（每个 isolate 记着上一次的结果）。锁住的 `dropbox2` 不碰。
  - rclone 里的令牌、App Secret 只在服务器上用，不进回包；`config/update` 的错误不进最近的错误（参数里是成员邮箱）。

团队令牌的 App 至少要勾：`members.read`、`team_data.member`、`account_info.read`、`files.content.write`、`files.content.read`（再加 `team_info.read` 更省事）。勾完点 Submit，再重新授权：以前拿到的令牌不会多出新勾的权限。

## 写进个人文件夹、后台测试，一键停掉所有作业（922）

用户要求：「若使用 dropbox团队令牌 应该向个人文件夹传输内容 而非团队文件夹，允许后台测试」「允许后台一键停止所有作业」。

**写进哪儿。** rclone 的 dropbox 远端决定从哪个命名空间看路径（rclone 源码 `backend/dropbox/dropbox.go`）：
- 设了 `root_namespace`：从这个命名空间看。
- 没设，路径以 `/` 开头：从账号的**根命名空间**看。团队空间里，根命名空间就是团队空间的根目录。
- 没设，路径不以 `/` 开头：不带 `Dropbox-API-Path-Root`，从**成员自己的文件夹**看。团队空间里是他的成员文件夹，别的成员看不到；老式团队和个人号是他自己的 Dropbox。

传输拼的路径都不带开头的 `/`（`dropbox:auto/…`，落点去掉了两头的 `/`）。所以只要 `root_namespace` 没设，团队令牌加 `impersonate` 写进的就是授权管理员的个人文件夹。

**`dbxtest { dst?, write?, fix? }`。** 每个 Dropbox 目标测一遍：不给 `dst` 就测全部，最多 3 个，一个接一个。每个目标做这些事：
1. `config/get` 读出远端的令牌。过期了就续一个，不写回 rclone。
2. 不带成员问 `users/get_current_account`。Dropbox 回「operates on a single Dropbox account」就是团队令牌：还没设 `impersonate` 的先补上（同 921），再用 `team/members/get_info_v2` 把邮箱换成成员 ID，以成员身份再问一次。
3. 用 `root_info` 比对 `root_namespace`：
   - `where`：`personal` / `team`（团队空间的根目录）/ `other`；
   - `teamSpace`：根命名空间和成员自己的不是同一个；
   - `home`：成员文件夹从根目录看的路径；
   - `path`：落点从根目录看的完整路径；
   - `acct`：这个账号的编号（934，见「让片库读这个 Dropbox 的 `/auto`」）。
4. 带 `fix` 时，`root_namespace` 指着别处就 `config/update { root_namespace: '' }` 清掉，再 `fscache/clear`。回 `fixed: 1, was`。
5. 从成员自己的文件夹看一眼落点。它本身是共享 / 团队文件夹，或者在这种文件夹里面（`sharing_info` 带的 ID 不是成员文件夹自己的），就回 `auto: 'shared'`：内容会进团队文件夹，只报告。还没建的回 `auto: 'none'`。
6. 带 `write` 时做一次写入测试：
   - rclone `operations/mkdir` 在落点里建 `.cuven-check-<时间>`；
   - 先在成员自己的文件夹里找，找不到再去团队空间的根目录找；
   - 从根目录看它的完整路径（`Dropbox-API-Path-Root`）；
   - 最后 `operations/rmdir` 删掉。

   回 `test: { ok, personal, path, cleaned }`。

回包里的成员邮箱打了码，没有令牌。`fix` 会改 rclone 的设置，控制台全自动时才带。

**`stopall {}`。** 停掉 VPS 上所有在跑的作业。
- `job/list` 的 `runningIds`（rclone 1.70 起有）新的先停，挨个 `job/stop`。一次最多 30 个（免费版一次调用最多 50 个子请求），没停完回 `more: 1`，再叫一次。
- 真 rclone 每个 rc 调用都占一个作业号，这一次自己的 `job/list` 也在 `runningIds` 里，按 `X-Rclone-Jobid` 跳过。
- 回 `{ ok, stopped, failed: [{ id, error }], more }`。列出来以后自己跑完了的（rclone 回 job not found）也算停了。
- 没有 `runningIds` 的老 rclone：看 `core/stats` 里正在传的文件属于哪个组，一组一个 `job/stopgroup`，回 `groups` 和 `partial: 1`。还在列目录、核对的作业停不到。

停下的作业 rclone 记成失败（context canceled），请求添加的看门狗过一会儿会从断点重开。要停住，控制台的「全部停止」默认先暂停请求添加的定时任务。

**`stats`。** `runningIds` 里去掉问的这两次调用自己（`core/stats`、`job/list` 的作业号）。`jobids` 照旧。

## 外部的限制是「等」，不是「重试」（923）

线上 2026-12-20：Dropbox 满了以后 rclone 报的剩余空间溢出成 8 EB 级的数，被当成「有空间」，同一批从 PikPak 整份重下 178 次、烧掉约 4.5 TB，把 PikPak 的本月下载流量用完了。

**稳定的代码**：错误回包、`job` / `jobs` 里多一个 `code`（没有这个字段 = 普通的错，照旧处理），另有 `say`（一句人话）。`ping` 的 `caps` 多一个 `'code'`。

| `code` | 什么时候 | 另外带的 |
| --- | --- | --- |
| `pk_traffic` | PikPak 这个账号的下载流量用完了（`monthly_download_size_exceeded`、`Downstream Traffic … has exceeded the limit …`），等重置 | `used`、`limit`（字节，原话里没有就是 `null`） |
| `dst_full` | Dropbox 满了（`insufficient_space`），或者开之前就算出装不下 | 开之前算出来的带 `need`（还要多少）、`free`、`remote` |

- 这两样回 422，不回 502：不是 VPS 抖了，再试也没用。VPS 自己的磁盘满（`no space left on device`）不算 `dst_full`。
- **问进度时当场停**：`job` / `jobs` 看见还在跑的作业报了这两种错，就 `job/stop`，回 `finished: true, success: false, stopped: 1`，`error` 是网盘的原话。
  - `dst_full` 马上停。`pk_traffic` 有文件已经在写时先不停，回 `draining`（还剩几个在写），都写完了再停。没停成的照实回还在跑，下一轮再停。
  - 停过的作业 rclone 之后只说 `context canceled`：原因记在 KV `tf:halt:<作业号>`（一天），再问还是同样的 `code`。
- **开之前先看**（`copy` / `batch-copy`）：
  - 问一次目标剩多少。装不下时列一次目标、减掉已经传好的再比，还是装不下就回 422 `dst_full`，不开。目标列不出来回 503 `retry`。没问到剩多少就不拦，和以前一样开。
  - 这个来源半小时内刚报过流量用完：回 422 `pk_traffic`，带 `from`、`since`、`retryAt`，不开。原生接口和 WebDAV 分开记（KV `tf:wait`），半小时后放一次过去试；`pikpak-probe` 探通了当场放开。已经在跑的照样接上。
  - `ping` 多回 `waits`：`{ pikpak: { at, used, limit } }`，现在在等什么。
- **容量归一化**（`tfRoom`，`about` 和上面的检查都用它）：用的 ≥ 总的 = 剩 0；剩余是溢出、负数、比「总 − 用」大的，取「总 − 用」；
  总、用、剩全是 0 或者没给 = 没问到，回 `ok: 0, unknown: true, free: null`，不能当成满，也不能当成有空间。
- **远端名字宽松收**（`config { set }`）：`dropbox3` 补成 `dropbox3:`，去空格，全角冒号、全角逗号都认，去重，大小写按 rclone 里已有的对。改了什么在 `fixed`（一句一条的数组）里。`dropbox2` 照旧拒绝。
- **`config` 多回 `remotes`**：`[{ name: 'dropbox3:', type: 'dropbox' }]`，锁定的带 `locked: 1`；只有名字和类型。问不到是 `null`，另有 `remotesError`。

**累计传了多少**：`job` 的 `bytes`（不带 `detail` 也有）是这个作业从开到现在实际传的字节，重试的也算在里面（按 rclone 的统计方式，没拿真作业量过）。同一项重开过几次，把每个作业最后的 `bytes` 加起来。924 起：
- `job { per: 1 }` 多回 `itemBytes: { '<[sub/]item>': 字节 }`，批量作业里每一项各传了多少（失败的、正在传的都算，只核对的不算）。rclone 只留最近 100 个文件，满了带 `itemsCut: 1`。
- `jobs { ids, bytes: 1 }`：跑完的作业也回 `bytes`（不带 `bytes: 1` 照旧不回，少问一次）。

## 小内存机器的并发（924）

线上那台 VPS 只有 1 GB 内存，照默认开 16 路传输、16 路检查，内存占到 97%。现在 `copy`（文件夹）和 `batch-copy` 开作业时按机器内存收：

- **自动**：每路约 44 MiB（分块 16 × 2 + 缓冲 8 + 连接 4），系统和 rclone 自己约 250 MiB，连同它们最多用七成内存：路数 = (内存 × 0.7 − 250) / 44，2–16 路。
  1 GB = 10 路，2 GB 以上 = 16 路（线上快照：5 路中位 51 MB/s，9–10 路 76–88，16 路 90）。检查：1.5 GB 以下 8 路，以上 16 路。缓冲照旧 8Mi。已经在传的先减掉，至少给 1 路。
- 调用方给的 `transfers` / `checkers` 是上限：要得少就开少的。回包里 `transfers`、`checkers` 是实际开的，收过的带 `limited`（为什么）。
- **内存紧**：高过 92% 之后开的作业减半，低于 80% 才放开；已经在跑的不动。占用优先用后台报的（`POST /api/link/mem { pct }`，15 分钟内算数），没有就按 `core/memstats` 估；两小时没消息就当不紧。
- **传输设置多三项**：`mem`（机器内存 MB，不填当 1024；变量 `VPS_MEM_MB`）、`xfers`、`checkers`（写死的并发 1–16，不填 = 自动；变量 `LINK_XFERS` / `LINK_CHECKERS`）。写死的照开，内存紧也不减，超过自动算的在 `load.warn` 里给提醒。
- `config`、`ping`、`mem` 都回 `load`：`{ mem, assumed, transfers, checkers, manual, hot, pct, warn: [] }`。`ping` 的 `caps` 多一个 `'load'`。

**该不该找人**：`about`、`dbxtest` 问不到时带 `code`：`auth`（授权失效，要重新授权）、`team`（团队令牌缺成员身份或权限，要去改 App）、`other`（网络、限流、VPS，过会儿自己好，不用找人）。

**面板手动开的转移**：碰上 Dropbox 满了、PikPak 流量用完会自己停下，等点「继续」；以前速度掉到 0 会被「低速自动暂停」停了又开。

## 单项复制的内存（914）

请求添加改成「共用并行预算」：批量收尾时接着开下一批，补传在空出来的路数里跑。这要求单项复制每路的内存和批量一样能算清楚。以前 `copy` 用 rclone 的默认值：
Dropbox 分块 48Mi、BufferSize 16Mi，每路约 64 MiB，路数由守护进程决定（默认 4）。914 起：

| | 目录（`sync/copy`） | 文件（`operations/copyfile`） |
| --- | --- | --- |
| Dropbox 连接串 | `chunk_size=16Mi,batch_mode=sync`（和 `batch-copy` 一样） | 同左 |
| `_config` | `Transfers` = `transfers`（1–16，默认 4）、`Checkers` = min(2 × transfers, 16)、`BufferSize: 8Mi` | `BufferSize: 8Mi` |
| 每路内存 | 约 16 + 8 = 24 MiB | 约 24 MiB |

- `sizeOnly` 的 `SizeOnly: true` 合进同一个 `_config`。统计组、`retry: 1` 接上、先建目录都没变。
- `ping` 的 `caps` 多一个 `'xf'`：有它，`copy` 才认 `transfers`。老的请求添加不带 `transfers`，照旧 4 路，只是每路内存小了。
- 算预算：批量 16 路约 16 × 24 = 384 MiB，加 rclone 本身约 100 MiB。单项复制按 `transfers × 24 MiB` 算进同一个预算。
- Dropbox 的 rclone 后端不支持多线程上传：单个文件一路最快约 5 MB/s，大文件（比如 80 GB 的 REMUX）只能靠多个文件同时传来提速。

**批量为什么默认从 WebDAV 拿，要不要改成原生 pikpak**（只给结论，默认先不改）

- 为什么是 WebDAV：历史原因，不是测出来的。面板最早就是 PikPak WebDAV → Dropbox；原生后端是 829g 为了改名、删除才加的（WebDAV 网关是只读的）。
  代码和更新记录里没有「原生后端下载慢 / 被限流」的记录。
- #18 剧集大量 `failed to open source object: Not Found: 404` 很像 WebDAV 的缓存：请求添加先用原生后端把剧集文件夹改名，WebDAV 那边的列表 / 路径还停在旧名字上，
  列到了新名字的文件、按路径去打开时网关找不到。909 起核对已经用原生后端列（同样的原因），传输还是 WebDAV。
- 改成原生后端的风险：
  - **API 调用多**：原生后端每打开一个文件都要先向 PikPak 的 API 要一个下载链接，16 路同时开、再加上断点续传的重开，API 调用比 WebDAV 多得多。
    PikPak 的 API 有频率限制，偶尔要 captcha 令牌，rclone 有退避，但撞上了会整批变慢、零散报错。小文件（字幕、图片）多的剧集最容易撞。
  - **速度**：下载走 PikPak 的 CDN，和 WebDAV 网关比，一般不会更慢，常常更快。但这台 VPS 上没测过。
  - **长时间传输**：下载链接会过期，rclone 断了会重新要链接，所以大文件传几个小时也接得上；只是每次重开又多一次 API 调用。
- 结论：
  - **剧集（改过名的，`sub` 是剧集区，或者刚改过名）走原生 `from: 'pikpak'`**：风险小、正好对着 404。剧集一批文件少、单个大，API 调用不多。
  - **电影批量先保持 WebDAV**：电影没被改名，WebDAV 没有缓存问题，16 路同时开原生后端的限流风险没必要冒。
  - 想整体换：先拿一批试（`batch-copy` 带 `from: 'pikpak'`），看 `job { detail: 1 }` 的速度和 `errors` / `lastError` 里有没有 `too many requests` / captcha。
  - 不管默认走哪边，请求添加最好做一个兜底：批量里某一项报 `failed to open source object` / 404 的，补传时自动带 `from: 'pikpak'`（`copy` 和 `batch-copy` 都已经支持）。

## 自己恢复（913）

把和 VPS / rclone 打交道的路径过了一遍。908 起 `vpsFetch` 已经按「请求有没有可能到了 rclone」分情况重试（边缘没连上源站的 52x 任何接口都重试；502 / 503 / 520 / 连接中途断只有只读 / 幂等的接口重试；超时不重试；最多 3 次、0.4 秒 / 1.2 秒退避、不超过原来的超时；有备用入口轮流走）。913 补上这几处一次抖动就要人管的地方：

- **KV 读一次失败**：以前 `tf:cfg` 读不到就当「没设」，控制台填的密码瞬间不见，回到 `VPS_PASS`，接下来 30 秒的调用全成认证失败。现在再读一次；还不行接着用上一次读到的。
- **控制台刚改了密码**：别的 isolate 手里还是 30 秒内的旧设置，rclone 回 401。现在 401 先重读一次设置，账号密码变了就再试一次（`/api/link/*` 和面板都是）。
- **面板登录过期**：页面里只读接口的重试碰上「没登录」直接停，不再白试三次。
- 会重复执行的操作（开传输、删除、改名）照旧不重试。

**`/api/link/ping` 的健康信息**（向下兼容，多回这些字段）：

| 字段 | 意思 |
| --- | --- |
| `ok` | 1 连上了 / 0 没连上（没连上时 HTTP 状态是 502 / 504 等，同时有 `error`） |
| `version`、`core`、`build` | rclone 版本、Worker 版本（`Cuven Bangkok 913 / (S)`、`913 / (S)`） |
| `ms` | 这一次问 rclone 用了多少毫秒（含重试） |
| `retried`、`via` | 重试了几次、最后是哪个入口答的（主入口 / 备用入口） |
| `errors` | 最近的错误，新的在前，最多 5 条：`{ at, path, status, error }`。这个 isolate 记的 + KV 里存的（`tf:err`，最多 5 分钟写一次，存 7 天）。rclone 自己回的逻辑错误（422，比如 job not found）不记 |
| `pass`、`store`、`login` | 设没设 rclone 密码、绑没绑 KV、面板登录开着（913 起恒为 1） |

## `/api/link/*`

都是 POST JSON，口令放在 `x-cuven-link` 请求头里。所有名字都只能是一层：不许有斜杠，不许有 `..`。

条目 / 目录接口都可以带 `sub`（910）：
- 不带或空：名字在 `auto` 下面，和 909 一模一样。
- 剧集区的名字（`AUTO_TV_DIR`，默认 `ram2`，不分大小写）：名字在 `auto/ram2` 下面。
- 别的值回 400。

不带 `sub` 时，名字不能就是剧集区本身（不分大小写），否则回 400。这样 `purge` / `verify` 一个叫 `ram2` 的条目，碰不到整个剧集区。

| 接口 | 做什么 |
| --- | --- |
| `ping` | 能不能连上 VPS（回 rclone 版本 `version`、这个 Worker 的版本 `core`）。910 起多回 `caps: ['sub', 'batch']` 和 `tv`（剧集区的名字） |
| `config {}` / `config { set }` / `config { reset }` | 912：看 / 改 / 清掉传输设置，见上面「传输设置（912）」 |
| `stats` | 912：rclone 的 `core/stats` + `job/list`（922 起 `runningIds` 里不算问的这两次自己） |
| `organize { dir }` | 删剧集文件夹里的广告文件（进 PikPak 回收站）。911 起一次最多删 40 个，多回 `left`（还剩几个没删），见「911 加固」 |
| `check { dir, total? }` | 整季完整性：ok / short / unsure / busy / skip / nonvid / bare。936 起里面有片库列不出来的视频（.ts、.iso…）时带 `unplay`（几个）、`unext`（什么格式） |
| `rename { dir, sub?, to?, tpl?, lang?, grp? }` | 按发行命名改文件夹名（`sync/move`，异步），回 `{ name, jobid, sub }`。`to` 是改完放在哪个区（不给 = 和 `sub` 一样）。上一次其实已经挪完的，回 `{ name, jobid, sub, done: 1 }`，见下面 |
| `job { jobid, detail? }` / `jobs { ids }` | 作业进度。作业不见了（rclone 重启过）回 `missing`。`detail: 1` 多回 ETA、文件数、正在传的文件（见下面） |
| `stop { jobid }` | 停一个作业 |
| `stopall {}` | 922：停掉所有在跑的作业，回 `{ stopped, failed, more }`，见「写进个人文件夹、后台测试，一键停掉所有作业（922）」 |
| `dbxtest { dst?, write?, fix? }` | 922：每个 Dropbox 目标写进哪儿（个人文件夹 / 团队空间），可以真的建、删一个测试文件夹，见同一节。934 起多回 `acct`（账号的编号） |
| `dbxlib { key, by }` | 934：让片库读第一个 Dropbox 目标里的 `/auto`，回 `{ ok, id, team }` 或 `{ ok: 0, error }`，见「让片库读这个 Dropbox 的 `/auto`（934）」 |
| `copy { item, kind, from?, sizeOnly?, retry?, transfers? }` | `webdav:auto/<item>` → `dropbox:auto/<item>`。补传时可以用 `from: 'pikpak'` 改从原生后端拿，`sizeOnly` 只按大小判断。`retry: 1`（911）：上一次没拿到回答，先看那个作业是不是还在跑，在跑就接上（`reused: true`）。914：目录收 `transfers`（1–16，默认 4，回包里有），每路约 24 MiB（见「单项复制的内存（914）」） |
| `verify { item, kind }` | 两端逐个文件核对（见下面），回 `ok`，以及缺了哪些（`missing`）、哪些大小不对（`differ`）、Dropbox 那边多了几个（`extra`） |
| `purge { item, kind }` | 删 PikPak 那份。本来就没了回 `{ ok: 1, gone: 1 }`（911） |
| `exists { item, sub? }` / `exists { items, tv? }` | `dropbox:auto` 里还在不在（不在了 = 已经人工发行）。`tv` 里是剧集区下面的名字，回 `{ exists, tv }` |
| `batch-copy { key, items, from?, sizeOnly?, transfers?, checkers? }` | 一批（最多 16 项）一个传输作业，见「批量传输」。同一个 key 的作业已经在跑，回 `{ jobid, reused: true }`（作业号没找到时 `jobid` 是 0，另带 `running: 1`） |
| `batch-verify { items, src? }` | 一批一起核对，回 `{ results: { key: 同 verify } }` |
| `batch-purge { items }` | 一批（最多 8 项）删 PikPak 那份，回 `{ results: { key: { ok } / { ok, gone } / { error } } }` |

### 连 VPS 的重试（908）

域名走橙云时，Worker → Cloudflare 边缘 → VPS 这一段偶尔会断。这时边缘回一张 52x 错误页，rclone 根本没收到请求。现在按「请求有没有可能已经送到」分情况处理：

| 情况 | 处理 |
| --- | --- |
| 521 / 522 / 523 / 525 / 526 / 530 | 请求没送到，任何接口都重试 |
| 502 / 503 / 520、连接中途断掉 | 请求可能已经送到，只重试查询类接口。开传输、删文件、改名不重试，免得开两次 |
| 524 / 超时 | 不重试 |

最多试 3 次，间隔约 0.4 秒、1.2 秒（带一点随机），总时长不超过这次调用原来的超时。面板的 `/api/rc` 也走同一套重试。

还是经常 523，就检查 `vps2.cuven.us` 的 AAAA 记录：VPS 没在 IPv6 上监听的话，Cloudflare 走 IPv6 就连不上。或者配上 `VPS_ALT`。

### 两端核对（909）

逐个文件比路径和大小：
- 源头用原生 pikpak 后端列目录。WebDAV 的列表会缓存，所以不用它。
- 路径按 Unicode NFC、不分大小写比（Dropbox 不分大小写）。

这些不算不一致：
- Dropbox 存不了的系统文件（desktop.ini、thumbs.db、.DS_Store 等）
- 没下完的临时文件（.part、.!qB、.aria2 等）
- Dropbox 那边多出来的文件

列目录失败时回 502（这次没核对成），不会回「不一致」。

### 批量传输（910）

请求中心一次能加几十部。以前每部单独开一个 rclone 作业，用 rclone 的默认值（4 并发、8 检查），一部接一部地传。现在一批（最多 16 项）只开一个作业，16 并发、16 检查。

`items` 里每项是 `{ item, kind, sub }`：`kind` 是 `file`（电影，直接在 `auto` 里）或 `dir`（剧集，一般在 `auto/ram2` 里）。结果按 key 回：带 `sub` 的是 `ram2/<item>`，不带的是 `<item>`。有一项不对，整批回 400，并在 `index` 里标出是第几项。同一项给两次的，只算一次。

`batch-copy` 一次调用做四步。前三步同时进行（以前一步接一步，`sync/copy` 可能拖到 59 秒才发出去，这时调用方已经因为 60 秒超时放弃了）：

1. **预检**：用这一批的过滤规则，递归列一次来源（`webdav:auto`；带 `from: 'pikpak'` 时列 `pikpak:auto`）。
   - 列回来有这批以外的文件，说明这台 rclone 不认过滤。这时回 409 `{ nofilter: 1 }`，不开作业，请求添加退回逐个传。不然一个作业会把整个 `auto` 都搬走。
   - 这次列表顺带给出每项的文件数和字节数（`items`、`total`、`files`），当进度条的分母。Dropbox 存不了的系统文件不计入。
2. **幂等**：同一个 key 的作业按 rclone 的统计组来认。调用方超时后重来，不会开出第二个作业。
   - 统计组每开一次换一个名字：第一次是 `tjb/<key>`，重开后是 `tjb/<key>/2`、`tjb/<key>/3`……rclone 不会删掉跑完的统计组，同名的新作业会接着上一次的字节数、文件数和错误往上加，所以重开不沿用旧名字。rclone 重启后统计组都清空了，又从 `tjb/<key>` 开始。
   - 不按「最新几个作业号」来认：真的 rclone（1.62 起）每个 rc 调用都占一个作业号，连同步调用也算，`job/list` 也只回 `jobids`，里面是 24 小时内的全部作业。
   - `core/group-list` 里没有这个 key 的组，说明 rclone 这次启动以来没开过，直接开。
   - 有这个 key 的组时：`job/list` 给了 `runningIds`，就挨个问还在跑的作业。没给的话，就看最新那一组的统计：
     - 有正在传或正在核对的文件，说明作业在跑，回 `{ jobid, reused: true }`。作业号在 `group-list` 里这一组前后的那段作业号里找，最多问 15 个；找不到时回 `{ jobid: 0, reused: true, running: 1 }`，这一轮不开。
     - 什么都没在传，可能是作业已经跑完、被停掉，也可能还在列目录（`CheckFirst` 会先列完两边）。找到了作业，就看它跑完没有；找不到，就先用 `job/stopgroup` 停掉这一组，再开下一组。这样同一个 key 不会有两个作业同时在跑。
   - `group-list`、`job/list`、统计、停组，有一样没问出来，这一轮就不开（502 / 503）。
3. 建好 `dropbox:auto`；这批里有剧集时，再建 `dropbox:auto/ram2`。超时 5 秒，不看结果（`sync/copy` 自己也会建）。
4. 开一个异步 `sync/copy`（超时 15 秒）。已经过了 40 秒就不开了，回 503，调用方下一轮再来。这个检查就放在发 `sync/copy` 之前（停组之后会再看一次），保证 55 秒以内回到调用方。`sync/copy` 的参数：
   - 来源：`webdav:auto`（或 `pikpak:auto`）。
   - 目标：`dropbox,chunk_size=16Mi,batch_mode=sync:auto`，从 `RC_DROPBOX` 推出来，只对这次调用生效。不开 batch_mode 的话，16 路同时上传会撞上 Dropbox 的 429。
   - `_config`：`Transfers` / `Checkers` 默认都是 16（可在 1–16 之间调），`BufferSize` 8Mi，`CheckFirst`（先检查完再传，进度条的分母不会往回跳），以及可选的 `SizeOnly`。
   - `_filter`：每项一条 `IncludeRule`，加上 `IgnoreCase`。文件是 `/[ram2/]<名字>`，文件夹是 `/[ram2/]<名字>/**`。名字里的 `* ? [ ] { } \` 全部转义：发行名里有 `[Full-4][CN-HK-EN]`，追踪码是 `[auto-tv…]`，不转义就成了字符类，那一项什么都匹配不到，作业却照样「成功」。

内存：16 × (16Mi 分块 + 8Mi 缓冲) + 100 ≈ 480 MB。默认的 48Mi + 16Mi 要 1.1 GB 左右，2G 的 VPS 会被 OOM 杀掉。

`batch-verify` 两边各列一次（用同一套过滤，同时发），按条目分开，每项走 909 的逐个文件核对。
- 哪边列失败，回 502 `{ side }`，不会回「不一致」。
- Dropbox 那边连 `auto` 都没有，算全缺。
- 来源那边一个文件都没有的条目，多回 `nosrc: 1`。补传也没用，调用方别一直重传。

`batch-purge` 最多 8 项，最多 4 个同时删。删的时候本来就没了，算删掉了（`{ ok: 1, gone: 1 }`），所以重试是安全的。全部都连不上 VPS 时回 502。不用按过滤规则批量删：过滤一旦没生效，删掉的就是整个 `auto`。

`job { jobid, detail: 1 }`：
- 统计组从 `job/status` 读，批量作业的统计组不是 `job/<id>`。
- 多回 `eta`、`elapsed`、`transfers` / `totalTransfers`、`checks` / `totalChecks`、`errors`、`lastError`，以及正在传的文件 `transferring: [{ item, sub, file, bytes, size, pct, speed }]`（按路径归到条目）。
- `jobs` 还是每个作业 2 次调用。

### 剧集区和改名（910）

- 剧集在 PikPak 和 Dropbox 上都放在 `auto/ram2` 下面，电影还是直接放在 `auto` 里。
- `rename { dir, sub, to }` 把 `auto/[sub/]dir` 挪到 `auto/[to/]<新名字>`。名字没变也照样挪（比如从 `auto` 挪进 `auto/ram2`）。名字和区都没变，才回 `{ same: 1 }`。
- 用到剧集区（`sub` 或 `to` 不为空）时，先建好目标的上一层，再看目标在不在：
  - 目标在、原来的也在，回 409 `{ exists: 1 }`。rclone 碰上已有的目标，会把两个文件夹逐个文件合并到一起。
  - 目标在、原来的不在了，说明上一次改名其实已经挪完了，只是回包丢了（PikPak 一下就挪完；`sync/move` 遇到 520 不重试）。这时回 200 `{ name, sub, jobid, done: 1 }`，不回 `exists`，免得调用方照原名往下走。`jobid` 是一个确认用的异步 `stat`（看新名字的那个文件夹），马上就会跑完、成功，所以老的调用方照常等作业跑完，再换成新名字。
- `sub`、`to` 都不带时和 909 一样。
- `exists { items, tv }`：只有给了 `tv` 才列 `dropbox:auto/ram2`，两次列表同时发。剧集区那个文件夹本身不算一个条目。名字不分大小写。

### 并发

Worker 每次调用最多同时开 6 个连接，多出来的要排队。`vpsFetch` 的计时在 fetch 之前就开始了，排队的时间也算进超时。所以 `jobs`（最多 12 个作业）、`organize`（删广告文件）和 `batch-purge` 都限制最多 4 个同时进行，结果还按原来的顺序回。

### 911 加固

这一版只动 `/api/link/*`，接口形状都向下兼容（老的请求添加照旧能用）。每条的根因写在 `worker.js` 开头的 911 注释里。

**子请求和总时长。** 免费版一次调用最多 50 个子请求，调用方（请求添加）60 秒超时。
- `organize` 一次最多删 40 个（1 次列目录，最多重试 2 次，再留点余量），45 秒以后不再开新的删除。没删的（超过 40 个的、没来得及删的、删失败的）都算进 `left`。每次都重新列，所以 `left > 0` 时再叫一次是安全的。以前一次最多 61 个子请求，第 50 个以后全失败，60 个以后的连提都不提。
- 单项 `verify` 两边同时列 / 同时 `stat`，和 `batch-verify` 一样（以前一个接一个，大的季两边各列 40 秒就是 80 秒）。回的错照旧：先看 PikPak 那边，再看 Dropbox 那边。
- `rename`：建目录 5 秒、不看结果；发 `sync/move` 之前已经过了 28 秒，就回 503 `{ retry: 1 }`，下一轮再来（重来安全，见下面）。
- `job` / `jobs` 的 `job/status`、`core/stats` 各 8 秒：`jobs` 12 个、4 个一轮，最多 48 秒。`batch-purge` 的 purge 25 秒，两轮最多 50 秒。
- `batch-copy` 找作业：`runningIds` 一次问 3 个，每次之前看截止（以前 16 个一个不落地问完，能到 54 秒）。问到的记下来，退到看统计时不再问第二遍，15 个名额留给没问过的。这个 key 开过、又问到截止还没问完，回 503，不再往下问。

**rclone 自己回的错。** rclone 的 rc 只有「没找到」回 404、参数不对回 400，后端出的事（PikPak / Dropbox 超时、限流、5xx、token 刷不下来）都是 HTTP 500 + JSON `error`。以前一律回 422，请求添加当成逻辑错误：熔断不开，每一行按满退避攒错，20 次后判死。现在：
- rclone 回 5xx、消息又像暂时性的（`timeout`、`connection reset`、`too_many_requests`、`too_many_write_operations`、`rate limit`、`service unavailable`、`HTTP 503` 这类），回 502。只认整词和带前缀的状态码，文件名、路径里的数字不算。
- 别的照旧 422（没找到、权限、参数）。`rc: true` 不变，「作业没了」「已经删掉了」的判断不受影响。
- `batch-purge` 算「全都连不上」改看 5xx，rclone 回的暂时性错误也算。

**让熔断看得见。** `jobs` 一个都没问到、而且全是 5xx（作业没了的不算），回 502，和 `batch-purge` 一样。以前回 200，请求添加的熔断把它当成「VPS 好好的」清零。

**回包丢了以后的重来。**
- 单项 `purge`：删完了、回包丢了，重来时本来就没了，回 `{ ok: 1, gone: 1 }`（以前 422，传完、核对完、删完的一项最后判失败）。
- `rename` 不带 `sub` / `to`（909 那条路）：挪之前先 `stat` 原来的。确实不在了才看新名字，新名字在 = 上一次已经挪完了，回 `{ name, jobid, sub, done: 1 }`（和剧集区那条路一样，`jobid` 是确认用的异步 `stat`）。别的情况（原来的在、看不了、新名字也不在）照 909 原样发 `sync/move`，不回 409。多一次 `stat`。真的 rclone 对 `_async` 调用当场回作业号，原来的不在了是那个作业失败，所以「重来时报错」的办法认不出这种情况，只能挪之前看。
- 单项 `copy` 都带统计组 `tjc/<[sub/]item>/<毫秒>`：每次一个新组，补传不和上一次的统计累加；平常不多问一次。带 `retry: 1` 时先查（同批量的 `linkBatchSlot`）：
  - 这一项最近开的那个作业还在跑：回 `{ jobid, reused: true }`，不开第二个。
  - 统计里在传、作业号没找到：503 `{ retry: 1 }`。
  - 查不清楚（`group-list` / `job/list` / 统计没问出来）：502。都不开。
  - 跑完了、停掉了：开新的（换一个组）。

**进度不往回掉。** `core/stats` 没问到、`job/status` 问到了：`job { detail: 1 }` 回 503（请求添加下一轮再问），不带 `detail` 的不回 `bytes` / `total` / `speed`（多回 `stats: 0`），老调用方保持上一次的进度。以前当成 0 字节，批量的进度一下掉回 0%。`jobs` 里跑完的作业不再问统计，每个省一次调用；单个 `job` 照旧回。

**要请求添加配合才生效的两处**（不配合也不会更糟）：整理回 `left > 0` 时，下一轮再叫一次 `organize`（最多几次）；`copy` 上一次暂时性失败、没拿到作业号时，带 `retry: 1`。

## 部署现状 / 运维要点

**现状**：仓库里是 936，线上是不是这一版用 `/version` 核对。[请求添加](../request/README.md) 2.9 用到的都在这一版里：批量传输和剧集区（910），整理的 `left`、单项 copy 的 `retry: 1`（911）。
请求添加按 `ping` 回的 `caps` 决定走不走批量、剧集区，30 分钟问一次。

**部署 / 换版本**
1. 粘贴 `worker.js`，部署。不改存储，也没有迁移；面板的任务进度存在浏览器本机，重新部署不丢。
2. 变量见上面的表。`LINK_KEY`、`VPS_PASS` 选「密钥」；`LINK_KEY` 和请求添加的 `LINK_KEY` 是同一串。
3. VPS 上的 rclone rcd 听在 `VPS_HOST:VPS_PORT`（默认 `vps2.cuven.us:8080`），要有三个 remote：`webdav:`（PikPak 的 WebDAV，读）、`pikpak:`（原生后端：整理、改名、删除、核对）、`dropbox:`。
   没装的话，面板「诊断 › 部署并检查」给一键命令（装 rclone、建 1G Swap、写 systemd 单元、自启），也有手动分步的。整台重来见下面「机器重装了、换了一台」。
4. 部署完打开 `/version` 对一下版本，再在请求添加的面板里点「测试连接」。

**机器重装了、换了一台**

网盘的登录（rclone 的远端）只存在 VPS 上，机器没了就没了。片库照常能看，但不进新片。照这个顺序建回来（机器没重来过、自查却报了 `remote_missing` 的，从第 5 步做起，点名哪个建哪个）：
1. 地址变了的先改地址：`vps2.cuven.us` 的 A 记录指到新机器（别加 AAAA，VPS 没听 IPv6），或者在账户控制台「服务 › 传输」改「VPS 地址」。
2. 在服务商的网页上打开 VNC（或者用 SSH），用 root 登录。
3. 打开传输面板「诊断 › 部署并检查 › 部署」，复制「整段粘贴执行」那一段，粘贴到 VPS 上。它会问 rclone 的用户名和密码：填和账户控制台「服务 › 传输」里一样的。最后一行是「部署完成」才算好。
   Swap、日志自动截断、开机自启、崩溃自己拉起都在这一段里，不用另外做。
4. 服务商那边有防火墙（安全组）的，放行端口（默认 8080）。回面板点「开始检测」，出来「连上了」再点「去添加 Remote」。
5. Dropbox：面板「配置 › Remote 设置 › 新建 › Dropbox」，名称填 `dropbox`（传输设置里改过名字的，填改过的那个），再填 App Key / Secret 和授权码。建完它自己读一次，当场说能不能用。
   「更多 Dropbox 目标」里写着的，一个一个照样建，名称对上。
6. PikPak：不用动手。账户控制台存着账号的，半小时内自己推过来，`pikpak:` 就建回来了；不想等，或者没存过，在「服务 › 索引库」把 PikPak 账号重新保存一次。
   建好以后片子直接从 `pikpak:` 拿，`webdav:` 不建也能传。
7. 还想走 WebDAV 的：「新建 › WebDAV」，名称填 `webdav`，地址、用户名、密码用 PikPak 给 WebDAV 单独生成的那一份。认出是同一个账号以后，来源自己切回去（最多半小时）。
   这一个只能手动建：`pikpak-auth` 带来的 `webdavUser` / `webdavPass` 只改已经有的 `webdav:`，不会新建。
8. 用自动分类的才要 `dropbox2`：面板建不了，在 VPS 上跑 `rclone config`。
9. 自查里没有 `remote_missing` 就齐了，再在请求添加的面板里点「测试连接」。

**日常看什么**
- 请求添加面板「系统」卡里传输（VPS）那一行：熔断了说明 VPS 连着几次没回，先看下面的排障。
- 内存：924 起按机器内存自动收并发（见「小内存机器的并发（924）」）；机器不是 1 GB 的，在传输设置里填 `mem`。面板上手动开的转移另算，并行参数在「转移能效设置」里调，别和批量同时开满。
- 想停一个作业：面板上停，或者 `POST /api/link/stop { jobid }`。请求添加把停掉的批量作业当成传完了：成员照常去两端核对，没传完的离开那一批、一个一个补传。

**排障**

| 现象 | 先看 |
| --- | --- |
| `/api/link/*` 回 404「没开放」 | 没配 `LINK_KEY` |
| 面板一直是「请从账户控制台打开」 | 从控制台「传输」点「打开原面板」进来；还不行看两边的 `LINK_KEY` 是不是同一串、两台机器的时间差没超过 1 分钟 |
| 面板说「只能连传输设置里的那台 VPS」 | 面板上填的地址和传输设置里的不一样：清空地址，或者到控制台改设置 |
| 回 401「口令不对」 | 两边的 `LINK_KEY` 不一样 |
| 回 500「还没配 VPS_PASS」/「VPS_PORT 必须是…」 | 变量没配，或者端口不在 Worker 允许出站的那几个里 |
| 经常 523 | `vps2.cuven.us` 的 AAAA 记录（VPS 没听 IPv6）；或者配上 `VPS_ALT` |
| 批量回 409 `nofilter` | 这台 rclone 不认 `_filter`。请求添加自动退回逐个传，6 小时后再试；升级 VPS 上的 rclone |
| rclone 进程被杀、作业丢了 | 多半是内存。面板「诊断工具」看日志、内存，建 Swap；请求添加会从断点重开（最多 5 次） |

**已知限制**
- 免费计划一次调用 50 个子请求、调用方 60 秒超时：911 的截止时间、一次最多删 40 个都是按这个算的。
- 仓库里的测试，rclone 全部是模拟的。rclone 的行为（1.62 起每个 rc 调用都占一个作业号、`_filter` 的 IncludeRule / IgnoreCase、Dropbox 的 `batch_mode=sync`）照 rclone 的文档写进模拟里，没有拿真的 rclone 跑过这几组测试。
- 16 路批量的内存（约 480 MB）是按分块和缓冲算出来的估计。VPS 换小了、或者调大了 `Transfers`，先在面板「诊断工具」里看内存。

## 测试

```sh
node transfer/tests/run.mjs
```

rclone rc 全部模拟，不需要网络和 VPS，也不用装依赖。共十九组（现在 23 + 11 + 13 + 162 + 16 + 42 + 18 + 35 + 28 + 29 + 59 + 35 + 131 + 78 + 47 + 63 + 14 + 167 + 92 项）：
- `link.mjs`：接口的基本功能；914 的单项复制参数（分块、缓冲、`transfers` 的上下限和默认、`SizeOnly` 合进同一个 `_config`）。
- `retry.mjs`：52x 重试、备用入口、批量接口。
- `verify.mjs`：逐个文件核对、补传换来源。
- `batch.mjs`（910、911）：批量传输 / 核对 / 删除、剧集区 `sub`、改名挪进剧集区、`exists { tv }`、作业 detail、并发上限。模拟的 rclone 按 `_filter` 的 IncludeRule 匹配，认反斜杠转义和 IgnoreCase。作业号和统计组也照真的 rclone 来：每个调用都占一个作业号（放在 `X-Rclone-Jobid` 里），`job/list` 只回 `jobids`，`core/group-list` 按建组的先后排。另外还测了：两轮之间隔了很多调用的重来、重开换统计组、改名「挪完了但回包丢了」，以及用虚拟时钟测的 40 秒截止。911 一节每条加固各有回归测试（虚拟时钟测总时长，子请求数，rclone 500 的分类，回包丢了以后的重来）。模拟的 rclone 也改得和真的一样：`_async` 的 `sync/move` 来源不在了，是当场回作业号、作业失败，不是同步回 404。
- `config.mjs`（912）：传输设置的看 / 改 / 清掉、KV 覆盖变量、密码加密、`stats`。
- `auth.mjs`（913）：通行证（对、过期、签名不对、换了前半段、有效期太长、重放、没绑 KV）、会话 cookie（改过、过期、换了 `LINK_KEY`、通行证冒充）、没登录 `/api/rc` 被拒且一次 VPS 都不连、密码只从服务器拿、别的地址被拒、Origin 检查、`/api/link/*` 照旧、`ping` 的健康信息、改密码后 401 自己接上、KV 读一次失败接上。
- `pikpak.mjs`（913）：`pikpak-check`、`pikpak-probe`、`about` 两边容量。
- `dst.mjs`（915）：「更多 Dropbox 目标」的存（格式不对、rclone 里没有、核对不了都不存；去重；清空；变量），每个碰 Dropbox 的接口带 `dst`、不给 `dst`、不在名单里的 `dst`，`about` 的 `dropboxes`（一个失败不拖别的），`ping` 的 `dsts`。
- `team.mjs`（921）：团队令牌。`about` 自己补上 `impersonate`（过期的令牌先续、以成员身份验一次、`config/update` 只改这一项、清缓存、再问一次），补好以后不再碰设置；缺 `members.read` / `team_data.member` 说缺哪个、不改 rclone；10 分钟内不重试；没有 `team_info.read` 时列成员（唯一的管理员；不止一位就不选）；令牌续不上；补上了 rclone 还不认；面板换码（团队令牌回 `impersonate`、个人令牌不带、缺权限 400）；回包和最近的错误里没有令牌、密钥、邮箱；面板脚本都能解析。
- `where.mjs`（922）：写进哪儿和全部停止。模拟的 Dropbox 里成员文件夹和团队空间的根目录各是一个命名空间，rclone 按 `root_namespace` 建在其中一个。
  - `dbxtest`：
    - 团队令牌写进 `/Boss/auto`；还没补 `impersonate` 的先补；个人号照旧；只看时不建文件夹；
    - 写入测试从根目录看到完整路径、删掉测试文件夹；
    - `root_namespace` 指着团队空间时，只看就报告，`fix` 就清掉；rclone 其实还写进根目录时，测试能认出来；
    - 落点是共享文件夹；`dst` 不对、口令不对。
  - `stopall`：
    - 只停 `runningIds`，新的先停；停不了的列出来；停之前自己跑完的算停了；
    - 一次 30 个，回 `more`；自己这次的 `job/list` 不停；
    - 老 rclone 按组停；VPS 连不上回错误。
  - `stats` 去掉问的这一次自己。
- `limits.mjs`（923）：流量用完 / Dropbox 满了的 `code`、看见了就停作业（收尾、没停成、换 isolate 还认得）、开之前看装不装得下、`tfRoom` 的各种怪数、远端名字宽松收、`remotes` 不带令牌。
- `load.mjs`（924）：按内存收并发、内存紧的减半和放开、写死的并发和提醒、`about` 的错误分类、每一项传了多少字节。
- `swap.mjs`（925）：换账号整条路（顺利、登不上、流量也用完、停不下来、慢、换到一半坏了退回去、同一个账号、没有 `auto`、WebDAV 对不上）、`health`（935：远端没了的说得出少了哪几个、去哪儿建；正在换账号的、没问到名单的不说）、`restart`、`/api/panel`。
- `ongoing.mjs`（930）：还在更新的季怎么改名。服务器和页面两份解析过同一张表；片库那边用真的 `Stream_v25.js` 里的 `tvParseName` 读改好的名字；文件补齐了才写 `[Full-N]`。
- `reauth.mjs`（932）：给已有的 Dropbox 重新授权。六种没成的情况原来的都一点没动；回包丢了、换到一半 VPS 没了；有作业在用时停掉再换 / 传完再换；两个页面同时换；留下的临时远端；令牌不漏。
- `dbxlib.mjs`（934）：把登录交给片库。个人号、团队令牌（成员一起交）、没有 `refresh_token` / App Key / Secret、授权被收回、App 少了权限、Dropbox 自己出错和限流；片库不收、不认口令、还是旧版、让跳走、连不上、认成了别的账号；rclone 和 Dropbox 出错。最后把所有回包、日志、KV 查一遍：没有口令、登录、令牌、邮箱。
- `logs.mjs`（933）：自查怎么看日志。切出来的旧日志也算、多久写满、什么时候才叫人、不认识的文件不看、只看不改。
- `mobile.mjs`（931）：用真的浏览器在 402×874、466×678（折起的 iPhone Duo）、360×740 上打开面板。每个页签、每块折叠展开以后：不横向溢出、能点的都有 44×44、字不小于 13、输入框不小于 16、说明气泡装得下自己的字；深色下字看得清、当场切换；看在传的并停一个、全部停止、新的 Dropbox 授权各走一遍，数点几下。没装 Playwright 就跳过。
- `with-tj.mjs`（928）：和请求添加的联合测试。真的 `transfer/worker.js` + 真的 `request/worker.js`（要 3.5.1 起，`TJ_WORKER=路径` 换一份，仓库里的不到就跳过），两边走真的 `/api/link/*`；假的只有 rclone rc、PikPak、Dropbox、影片库、片库、D1 / KV，时间是假的。
  走一部电影、一季剧、一批；每一步上换 PikPak 账号（换成、换不成、停不下来、退回去、再换回来）；rclone 重启、作业号从头数；KV 读到旧的；VPS 连不上 1 小时；流量用完、人机验证、Dropbox 满了 / 问不到。`TF_FROM=旧版 worker.js` 多跑一组「旧版跑到一半换成现在这版」。`ONLY=名字` 只跑几条，`LOUD=1` 打印每一次调用。
