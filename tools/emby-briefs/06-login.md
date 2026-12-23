# 6 登录、权限、多条线路

依据：`report-login.md`、`report-proxies.md`；试做的改动 `proto-lines.diff`。起点里已经有：出错的几种和文案、`ExternalServer.policy`（登录时存）、`ExternalSecret.stale`、`ExternalServer.lines`（只有字段）、`needsSignIn` 只剩真的要登录的几种。

## 必做

1. **旧密码会把账户锁住**：登录被 401 拒过 → `ExternalSecret.stale = true`（钥匙串，重开 App 也在）、`status = .failed(.signIn)`；`media()` 见到 stale 直接抛 `.signIn`，不发请求。被 403 / `.denied` 拒的只记 15 分钟（可能是临时锁定）。
   用户重新输密码（`add()`）就清掉。`ServerProblem`（ServerViews 约 46 行）和设置里那一行：`needsSignIn` 时「重试」换成「登录信息」，直接打开那张表单。令牌作废、密码没变的，照旧自动重登一次。
2. **偶尔一个 403 不能让整台消失**：只有登录那一步的 403 才算要重新登录。清单、搜索的 403：写「无法更新」，留在 `reachable` 里，照旧刷新、搜索；「更新」点了就重试（ExternalServersView 约 196 行）；连着 403 就把自动刷新的间隔翻倍（最长 2 小时）。
3. **权限**：`policy` 每次刷新顺手更新（没挑库的刷新本来就问 `/Users/{id}`；挑过库的一天多问一次）。`plays == false` → `ExternalStore.open()` 抛 `.refused`，不发请求。不许下载的归会话 7。`policy` 变了 `save()`。
4. **多条线路**（`proto-lines.diff` 是试做，照它的意思写）：`ExternalServer.lines`，`base` 是正在用的那条，编号不变。
   - `media()` 只在连不上、502–504、52x 时按先后问别的线路的 `/System/Info/Public`，`serverId` 对得上才换，一分钟最多一轮，同时来的等同一次；401 / 403 / 404 / 429 不换。正在放的不动，断了由播放器的恢复在新线路上接着。
   - 换了以后：清 `links`、分集缓存、`Precache` 里存的地址；清单里图片的地址换前缀；`trusts()` 和 `ExternalImageTrust` 认每条线路（各自的证书）；`ExternalCloud.shared.serversChanged()`。
   - 界面：「登录信息」那张表单下面一行「线路」→ 一页名单：选一条（打勾）、「添加线路」（填地址，验过是同一台才收）、左滑删除；进去时各测一次快慢（写毫秒，连不上的写「无法连接」）。服务器给了线路表的（`GET <base>/emby/System/Ext/ServerDomains`，返回 `{data:[{name,url}]}` 一类，没有就算了）列出来让人选。不自动按快慢换。只给 Emby / Jellyfin。
5. **改地址不用重输密码**：「登录信息」里密码留空、用户名没改、认出来的 `serverId` 和原来一样 → 由 `ExternalStore` 从钥匙串取存着的密码去登录，不交给界面；`serverId` 不一样必须重输。占位字「密码（不改可留空）」。明文地址的提醒照样要问（`!password.isEmpty` 那处把存着的也算上）。
6. **存的是 http，服务器强制 https**：同一主机从 http 跳到 https 时记下新的协议和端口，刷新成功后换掉 `base`（先通了一次再存），连接重开。https → http 不跟。
7. **登录说清楚**：停用、锁定、不许这台设备、防火墙、人机验证，文案都有了，核一遍每一种在 4.7 / 4.8 / 4.10 / Jellyfin 上走到的是对的那一句。设备编号从 UserDefaults 挪进钥匙串（重装还是同一台；老的搬过去，不能变）。

## 能做就做

- **换了域名**：GET 跟到别的主机后 401、或 POST 拿到 3xx 时 `identify(base)` 一次；`serverId` 一样、新旧都是 https → 换 `base` 再登录；原来是明文的不自动跟：那一行写「服务器的地址已变更」，点开表单、新地址已填好。
- `/Users/{id}` 偶尔 502：重试一次，再不行用上次的结果。
- 图片：404 的记 10 分钟不再要；429 照 Retry-After；报自己的 User-Agent（`Core/ImagePipeline.swift`，只对外接服务器的地址，插最小的一处）。

## 注意

- `ExternalStore.swift` 你是主人，但会话 4、7、9 会各插一两行。登录、刷新的次序别大改，函数名别改。
- `report-login.md` 里「不做」的照样不做（点头像登录、API Key、Emby Connect、4.6 以前、内外网自动切换）。
- 表单在 iPhone Duo 折起时要能滚到「连接」。

## 测

`tests/emby/offline.swift`（假的服务器：401 两次只登录一次、stale 不发请求、403 不掉线、换线路的几种）、`node tests/emby.mjs`、`ONLY=external node tests/ios.mjs`。真的服务器：`emby`、`emby47`、`jellyfin`：改密码、停用账户、关掉播放权限各试一遍。换线路用本机两个端口的反代试。
