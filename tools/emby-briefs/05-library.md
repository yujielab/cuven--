# 5 媒体库：家庭视频、音乐视频、合集、筛选、收藏

依据：`report-library.md`。里面「没有海报的灰卡」「没写集号的集」「一个文件两集」起点里已经做好了；演员页、预告片、剧照、更多××归会话 7；CD1/CD2 归 3。

## 必做

1. **家庭视频、音乐视频库**（`homevideos`、`musicvideos`）：`libraries()` 放行；`page()` 按库的种类问 `Video` / `MusicVideo`；`titles()`、条目自己认得的种类也加上（不然点开是空的、看了一半的被当成「没了」）。
   - `ExternalMovie.clip = true`。它们不是电影：不进影片库、不进首页最新、不参加合并、不拿名字去认是哪一部、不问 TMDB、不进 `look(for:)`；片名哪儿都不发（字幕代取、日志也不行）。
     片库里用 `Meta.type = "clip"`，`AppModel` 的 `derive()` 像跳过剧集那样跳过它。
   - 只出现在服务器那一页和「继续观看」。画面是 16:9 的截图：用宽卡（`DSWideLockup`），名字写在画面左下；没有图的写名字。
   - 排序只有「最新加入」「片名」（音乐视频再加「上映日期」）。搜索带上 `MusicVideo`、`Video`，但不和同名的电影并成一张。
   - 点开就放，不必有详情页（或者一页极简的：名字、时长、播放、下载）；「上映日期」「评分」这些没有就不写。
2. **合集**（`boxsets`）：`/Views` 里有就在服务器页照它的先后给一排，标题点进整页；点一个合集走现有的 `.serverLibrary`，`ExternalRoot(type: "set")`。取里面的：`ParentId=<合集>`，**不带** Recursive、IncludeItemTypes、SortBy，只留电影和剧，收起排序菜单。
   没海报的写名字。`newest`、搜索、「这部有没有」都要把 boxsets 排除。不并进 App 自己的「合集」（那是片段）。合集里带合集的不展开。
3. **筛选**：整库页的菜单里，排序下面加「没看过」「收藏」「4K」和「类型」「年份」两个子菜单；剧集库把「4K」换成「连载中」。
   `ExternalFilter`（unplayed、favorite、uhd、airing、genres、years）放进 `ServerFeed.Scope.library(server:root:sort:filter:)`，`page()` 拼成 `IsPlayed=false`、`IsFavorite=true`、`Is4K=true`、`SeriesStatus=Continuing`、`Genres=a|b`（竖线）、`Years=2021,1994`。
   类型名原样发给服务器，显示时过 `ExternalGenre.chinese`；`/Genres` 每个库第一次点开菜单才问一次，存 7 天；年份本机从今年往回列（分成近几年和年代，别列一百行）。菜单图标平时 `line.3.horizontal.decrease`，选了的用填实的那个；没有结果给「清除筛选」。
   Jellyfin 的参数名、行不行都要核（`IsPlayed`、`Filters=…`、`SeriesStatus`、`Is4K`、`IsHD`）。
4. **收藏**：服务器那一页最前面一排「收藏」（用上面的筛选取，打开才取；空的不出现；不写数量），标题点进整页。加、取消收藏的菜单由会话 4 做。

## 能做就做

- `LatestItemsExcludes`：没挑库、又在 Emby 里藏过库的，`newest()` 改问 `/Users/{uid}/Items/Latest` 两次（Movie、Episode，Limit=40）。看报告里哪几个版本认。
- 4.7 / 4.8 的库里同一部出两张卡：`ServerFeed` 去重时再认「种类 + TMDB 编号」。
- 3D：服务器给的 `Video3DFormat` 和文件名里的 3D / HSBS / SBS / HOU，版本写「1080p · 3D」，排在 2D 后面（`EmbyNaming.file` 补进名字；`UI/DetailAbout.swift` 的 `MediaSpec` 归会话 7，只插最小的一处）。
- `news`（用过的那几部的核对）在 Jellyfin 10.8 上：看着的片子多了一个版本以后，打头的编号会变，旧的被当成「没了」。判「没了」以前先按片名搜一次（`matching(full: true)`），搜到同一部的换过去。
- Emby 4.7 上有几个版本、没指明要哪一份时，`pick` 要挑文件名对得上的那份（函数归会话 1，发现要改就告诉它的分支主人：写在汇报里）。
- 一季分在两个文件夹里的（4.7、10.8 给两条）：同一台服务器上同一部剧的几条并起来，集数取并集。
- 大库：`/Genres`、收藏、合集这几个请求 8 秒没回来就算了，不耽误页面；一页里不多发。

## 测

`node tests/emby.mjs`（离线：每种筛选拼出来的参数、合集里取东西的参数、clip 不进影片库）、`ONLY=external node tests/ios.mjs`、`tests/webdav.mjs`（并库那部分）。
给 `LibrarySearch` / `TitleIndex` 加几条用例（现在没有）：同名不同年、有编号没编号、clip 不混进来。真的服务器：`emby`、`emby47`、`jellyfin`（自己建 homevideos、musicvideos 库和一个合集，办法见 `tests/emby/start-emby.sh`）。
