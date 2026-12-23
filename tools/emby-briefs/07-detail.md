# 7 详情页、演员页、下载

依据：`report-library.md`（演员页、预告片花絮、剧照、更多××）、`report-proxies.md` 和 `report-login.md`（下载权限、下载接口、并发）。`WebDetail` 里剧集页的已看、进度、「标为已看」归会话 4；一起看的入口归 10；`MovieMenuItems`（Motion.swift）归 4。

## 必做

1. **下载守规矩**：
   - `policy.downloads == false` → `ExternalStore.hasOriginal` 回 false（详情页、弧形菜单的下载钮自然没有），正在排的停下，说「此服务器不允许下载。」（`.noDownload`）。已经下好的照旧能放、能删。
   - 下载改走 `/Items/{item}/Download?mediaSourceId=`（4.7–4.10 都认 Range、分得清版本；Jellyfin 核一遍）。回 401 / 403 → 停，`.noDownload`，不改走播放地址。
   - 一次只下一部，一部最多两段并发；别的主机回 403 / 503（网盘直链只许一两条连接）→ 降成一段，不是失败；429 照 Retry-After。
   - 分成几段的（`ExternalMovie.parts > 1`）：几段一起下太绕的话，先不给下载钮，汇报里写明。
   - 下载好的、有 `label` 的集（没写集号的）离线放的时候标题对不对：看 `UI/DetailDownload.swift` 约 274 行的 `PlayRequest`，把 `label` / 副标题带上。
2. **预告片、花絮**：`ExternalMovie.trailers / extras`、`ExternalShow.trailers / extras` 已经有数了，大于 0 才问（新文件 `External/EmbyClient+More.swift`）：Emby 和 Jellyfin 10.8 是 `/Users/{uid}/Items/{id}/LocalTrailers`、`/SpecialFeatures`，新的 Jellyfin 是 `/Items/{id}/LocalTrailers?userId=`、`/Items/{id}/SpecialFeatures?userId=`。
   Apple TV 有预告片时照旧用它的，没有才用服务器的；花絮接在同一排后面，卡上写它自己的名字，画面用服务器的截图。点了交给 `PlayerCoordinator`（`ExternalStore.open` 拿编号就能放），**不记进度、不进「继续观看」、不向服务器报看过**、不找在线字幕。剧的花絮有的版本是空的。
3. **剧照**：没有 TMDB 剧照的，用 `ExternalImages.stills`（取全资料时已经带回来了），接进详情页「剧照」那一段；TMDB 有的仍用 TMDB 的。
4. **演员页**：`ExternalPerson.id` 有了。没有 TMDB 编号的人：取他的条目拿 `ProviderIds.tmdb`，拿到就照平常的演员页走。有编号的：`IncludeItemTypes=Person&AnyProviderIdEquals=tmdb.<编号>` 在服务器上找到人（Jellyfin 不认这个筛选：按名字找再核编号），再 `PersonIds=<编号>&IncludeItemTypes=Movie,Series` 取作品，经 `AppModel.host` 换成卡，接进「作品」，和片库里的按 TMDB 编号去重。每台 2 个请求，10 分钟内不重问，8 秒没回来就算了。

## 能做就做

- 「更多××电影」：外接的片子、有类型、片库里凑不满 3 部时，滚到那一段才问一次 `/Items/{id}/Similar?…&Limit=12`（剧用 Series），换成卡，标题照旧。没问成就不出现。
- 按年份、类型点进去的页：片库的列完以后接着列服务器上的（`EmbyClient.page(in:years:genres:…)` 已经有，看现在接没接上、翻页对不对）。
- 版本菜单：3D 的认得出（`MediaSpec`、`DetailVersionMenu.labels`、`rank` 排在 2D 后面）；同规格两份的用大小分开；「1080p」这类只在有几个版本时出现，照现在的写法。
- 音乐视频、家庭视频（`ExternalMovie.clip`）误点进详情页时不出现「评分」「演员」这些空段。

## 注意（下载这块以前踩过的，别弄坏）

`isGone(_:of:)` 拿不准时回 nil；媒体服务器定位只靠路径里的编号，WebDAV 要清单里有；`hasOriginal` 清单里没有的当有；`episodeFiles(_:)` 服务器 8 秒没回就列已经下好的；路径写法 `ext:…` 不能变；光盘文件夹、镜像（`ExternalFile.disc`）不给下载。

## 测

`ONLY=offline node tests/ios.mjs`、`ONLY=external node tests/ios.mjs`、`node tests/emby.mjs`。真的服务器：`emby`、`emby47`、`jellyfin`、`jellyfin108`：预告片和花絮（在库里放 `trailers/`、`behind the scenes/` 文件夹）、不许下载的账户、下载一部并断线续下。
