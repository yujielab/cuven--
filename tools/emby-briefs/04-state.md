# 4 观看状态和服务器互通

依据：`report-state.md`（全部）。试做过的代码：`proto-state.swift.txt`（EmbyClient+State 和 pullState 的草稿，三个版本各 31 项跑通）、`proto-state-check.swift.txt`（那 31 项检查，照它改成 `tests/emby/live.swift` 里的用例）。先读这三份。
上报（report 的参数、片长、会话编号、失败时调 `owe`）归会话 1。

## 必做（报告里的 must，规矩照报告）

1. **拉**：`External/EmbyClient+State.swift` + `ExternalStore+State.swift`。打开 App、下拉刷新、打开服务器那一页、回到前台（播放器没开、离上次 60 秒以上）各拉一次 `/Users/{u}/Items/Resume`。平时 1 个请求，最多 4 个。选了几个库的一个库一个请求。
   Jellyfin 没核过：先起 `jellyfin`、`jellyfin108` 看它的 `/UserItems/Resume`（新）、`/Users/{u}/Items/Resume`（旧）给不给下一集、有没有 `HideFromResume`、`OfflineActions`；没有的照报告里的退路做。
2. **谁听谁的**：本机没有待补的 → 听服务器；有 → 拿「开始放」的时间和 `LastPlayedDate` 比（差 5 秒算同一次，钟差用响应头 Date 校正）。位置 > 0 优先于 Played。已看且位置 0：电影删掉，集记 100%。差 15 秒内不动。
   从没进过 Resume 的本机记录不当成「被拿掉」。写进 PlaybackStore 用新函数 `absorb`（不触发云同步、不当成用户刚看的）。
3. **下一集、没点开过的剧**：`WatchEntry.queued`（起点里已经加了字段）；`continueWatching` 认它；`season(path:)` 对带季的外接路径也退到整部剧；不认识的剧一次 `titles(ids, brief: true)` 问回来收进清单（绕开 `put` 会丢掉没有季的剧那一条）。
4. **版本不同按集号对**：并的时候按「季的路径 + 集号」找本机那一条，沿用它的路径。`nextUp`、`Player.resume` 排后面几集按路径找不到时退到按集号找。有 `label` 的集不按集号配。
5. **补报** `owe`：每个条目留最后一条，落盘（文件名带 userId，绝不用甲的令牌补乙的）；下次拉完先用 `Ids` 问一次现状，服务器更新的丢掉，剩下的 `POST /Sync/OfflineActions` 一次最多 20 条；没有片长的改发 `POST …/UserData`；Jellyfin 每部补一条 Stopped。不用 MarkPlayed、MarkFavorite。
6. **详情页**：`ExternalEpisode.state`、`ExternalSeason.state` 已经解出来了。分集卡的「已看」、进度条、`nextUp`、停在哪一季都用上（两边都有的用新的；看过一部分的停在第一个没看完的季）。拉回来发现这部剧变了，清掉它的分集缓存。
7. **从继续观看移除**：主页卡片的菜单、「继续观看」那一页的卡加「从继续观看移除」：外接的发 `HideFromResume?Hide=true`，本机标 `hidden`（位置留着）；没网记着下次补。「清除」给正列着的外接卡各发一个（两个两个发，最多 20）。拉的时候，开始时间早于那一笔的不收。绝不用 `DELETE PlayedItems` 来清。

## 能做就做（报告里的 should）

- 「标为已看 / 标为未看」（集、季、外接的电影、剧）；「收藏 / 取消收藏」（外接卡片的菜单）——菜单都由你加在 `Motion.swift`、`WebDetail` 的分集卡、季菜单里。服务器页上「收藏」那一排由会话 5 做。
- 同一台服务器换了 Emby 用户：清掉前一个人的外接进度、待补的、清掉的那几笔，再拉一次（`ExternalStore.add` 里插一行）。
- 同一部片几张卡：`AppModel.continueWatching` 去重（电影按 TMDB 编号，剧按 showKey 加季，留最近看的）。
- 「几个人共用一个账号」的开关**不做**（用户要求设置里只留一个开关）。

## 和会话 9 的边界

9 把外接影片的进度同步到 Cuven 云端（`/v1/data/external`）：从云端合进来的条目不算「本机待补的」，服务器上更新的照样盖过它。`WatchEntry` 的字段以起点为准，别改名。

## 测

`tests/emby/offline.swift`：谁新听谁的、位置 > 0 又是已看、下一集没有时间、没进过列表的不隐藏、清掉的不回来、版本不同按集号对、老数据解得开。`ONLY=progress|external|offline node tests/ios.mjs`。真的服务器：`emby`、`emby48`、`emby47`、`jellyfin`、`jellyfin108`，照 `proto-state-check` 全跑一遍。
