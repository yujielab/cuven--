# 十个会话并行：共同的约定（临时的，合并前由主会话删掉）

用户要求：「为emby添加完整兼容性支持」「允许后台监控 用户的emby和其他第三方服务器」「允许用户授权第三方服务器遥测和同步数据到Cuven云端储存」
「一键同意不要分很多」「允许emby库也有一起看 允许用户分享emby库凭证和一起看的影片地址给Cuven后台」「开10个兄弟会话全速推进」。

共同起点是分支 `cuven/sharp-noether-ta6xjy`。每个会话只做自己那份任务书（`01-…md`～`10-…md`），推到自己的分支；主会话（`session_01GV2vmLHpzRMWM852S2uzNW`）合并、编 IPA、开 PR。

## 分工（谁是哪些文件的主人）

| | 分支 | 任务书 | 主人的文件（`ios/Cuven/` 下） |
| --- | --- | --- | --- |
| 1 | `cuven/emby-1-playback` | 01-playback.md | External/EmbyClient+Stream、ExternalPlayback、ExternalReader、ExternalHTTP、ExternalFilm；ExternalModels 里 ExternalStream |
| 2 | `cuven/emby-2-subtitles` | 02-subtitles.md | External/ExternalSubtitles、ExternalRelay、ExternalReel、Engine/EngineCaptions、Remux/RemuxPlaylist、Remux/SubtitleClean；EmbyClient+Stream 里 `subtitles` `format` |
| 3 | `cuven/emby-3-player` | 03-player.md | UI/Player/*、UI/PlayerTabletop、Core/Player（换集、排队、片头片尾）；新文件 External/EmbyClient+Chapters |
| 4 | `cuven/emby-4-state` | 04-state.md | External/EmbyClient+State（新）、ExternalStore+State、Core/Stores 里 PlaybackStore 和 continueWatching、UI/HomeView、UI/ShelfView、UI/Motion、WebDetail 的剧集页那几处 |
| 5 | `cuven/emby-5-library` | 05-library.md | External/EmbyClient+Browse、EmbyClient+Kept、ExternalBrowse、ExternalKept、UI/ServerViews、UI/LibraryViews |
| 6 | `cuven/emby-6-login` | 06-login.md | External/EmbyClient、ExternalStore（增删改、登录、刷新）、ExternalConnect、ExternalAddress、ExternalText、UI/ExternalServersView |
| 7 | `cuven/emby-7-detail` | 07-detail.md | UI/WebDetail（剧集页以外）、UI/ActorPage、UI/DetailVersions、UI/DetailAbout、UI/DetailDownload、Core/Precache、External/ExternalSource、ExternalCopy；新文件 External/EmbyClient+More |
| 8 | `cuven/emby-8-cloud` | 08-cloud.md | watch/* |
| 9 | `cuven/emby-9-sync` | 09-sync.md | External/ExternalCloud、Core/CloudSync、Core/NewTitles；新文件 UI/ExternalCloudViews |
| 10 | `cuven/emby-10-watch` | 10-watch.md | Core/WatchParty、UI/WatchPartyViews、UI/WatchInvite；新文件 External/ExternalShare |

- 主会话自己在做：打开详情页时问服务器文件多大，外接影片也显示「流量能效」（新文件 External/ExternalStore+Size.swift；WebDetail 两处 `stats`、ExternalShelf 里 `Video(…size:)`、`EpisodeFile(…size:)` 各插一处）。别的会话不要做这个。
- 别人的文件只做最小的插入（一两行，调自己的函数），不改名、不挪动、不重排、不顺手整理。插了哪几处，在汇报里写明。
- 新代码尽量放进自己的新文件。`ios/Shared/L10n/L10n.en.json` 大家都加，合并时按键并起来，不用怕冲突。
- 要别人那份里的东西：先看有没有推上来（`git fetch origin <分支>`，只读，不要合进来）；没有就照任务书写的名字约定着用，自己那边放一个最小的替身，汇报里写明。

## 起点里已经有的（不要重做）

- 模型：`ExternalPolicy`（能不能放、下载、转码，存在 `ExternalServer.policy`）、`ExternalLine` / `ExternalServer.lines`、`ExternalSecret.stale`、`ExternalState`（看过、看到哪儿、收藏）、
  `ExternalChapter` / `ExternalStream.chapters`（4.10 取流时就有；别的要另问）、`ExternalMovie.clip/parts/trailers/extras/state`、`ExternalEpisode.last/label/state`、`WatchEntry.queued/hidden`、
  `ExternalError` 的 `.denied .blocked .challenged .refused .noDownload .limited .noStream`（中英文案在 `ExternalText`）。
- 没写集号的集：文件名认得出的照文件名，认不出的编 1001…，`label` 是日期或名字；一个文件几集的有 `last`。
- 服务器页的卡一出来就有海报、字标；没有海报的写片名（`DSPosterLockup.bare` 等）。
- 占位的空函数：`ExternalStore.owe(…)`（会话 4 填）、`ExternalCloud`（会话 9 填）。
- 调查报告（`report-*.md`）和试做的代码（`proto-*`）就在这个文件夹里：都是在真的 Emby 4.7 / 4.8 / 4.10、Jellyfin 上量过的，照着做，不用重新调查。

## 规矩（和 CLAUDE.md 有出入的，以这里为准）

1. **不开 PR、不合并、不给用户发 IPA、不改版本号、不动 README 和 `ios/project.yml`**：都由主会话做。要写进 README 的话放在汇报里。
2. **不上线任何服务**：不跑 `watch/deploy.py`，不往 Cloudflare 写任何东西（容器里的凭据是真的）。
3. 不做截图、不加界面测试（用户要求）。用户用真机看。
4. 源码注释用中文，照旁边的写法：短、说为什么。界面文案 `L("…")`，英文加进 `L10n.en.json`（键按字典序、缩进 2），再跑 `python3 -I -B tools/l10n/l10n.py check`。
   文案不写进 `static let` / 全局常量；日期、数字用 `L10n.locale`。错误标题写「无法……」；不出现「片源」二字；不显示部数、个数；不在设置卡片下面加解释文字；正式版不显示技术细节。
5. 不扫库，不定时去问，不多发请求：人多的服务器会限流、会封号。不冒充别的客户端，不绕过服务器给账户的限制。
6. 隐私：外接服务器的地址、文件夹、文件名、影片地址不发给任何别处。只有用户「一键同意」以后才交给 Cuven 云端（见 `cloud-contract.md`），不给第三方。家庭视频、音乐视频的名字哪儿都不发。
   口令、令牌不打印、不写日志、不进仓库。
7. 版面要在 iPhone、iPad、iPhone Duo（折起时侧边一列放状态栏和导航）上都对。
8. 分清必要和次要：会编不过的、会坏掉现有功能的要查；纯样式的不用反复查。任务书里标了「必做」的先做完、推上去，再做「能做就做」。
9. 没有指明的人用 TA。汇报、代码、提交里不写你是哪个模型（提交结尾照你自己系统提示里的署名）。

## 开工

```bash
bash tools/emby-briefs/setup.sh                 # 装编译器、ffmpeg（两三分钟，放后台跑）；后面可以跟要起的测试服务器：emby emby48 emby47 jellyfin jellyfin108
. /tmp/cuven-tools/env.sh                       # SWIFTC、LD_LIBRARY_PATH；每条命令前都要
bash tools/typecheck/check.sh                   # 半分钟：片库、外接、下载、同步那部分真的编一遍，全部 Swift 查写法。界面编不编得过看 CI
node tests/emby.mjs                             # 离线 40 秒；起了服务器再给 EMBY_URL / JELLYFIN_URL 就对着真的走一遍
ONLY=external node tests/ios.mjs                # external offline progress misc requests watch live；不写 ONLY 是全部，60 秒
node tests/webdav.mjs                           # 80 秒
node tests/remux.mjs; node tests/remux-mp4.mjs  # 动了换封装的才跑
```

- `tests/emby/*.json` 是录下来的回应，**不要重录**（只许主会话重录，不然合不起来）。改了问法以后「要重录」那一两条会不过，是预期的，汇报里写明。加新的问法时，离线用例用假的回应（`Fake`）写。
- 各自加的测试放进 `tests/emby/offline.swift`、`tests/ios/*.mjs` 里自己那一段（开头写一行注释说是哪一块），别改别人的用例；真的要改时在汇报里说明原因。
- 测试服务器的账号在 `/tmp/cuven-servers/<容器名>/accounts.env`，是当场随机编的，不要打印、不要提交。

## 提交、推送、汇报

- 一块做完、上面的检查过了再提交；标题照仓库的写法（「App：……」）。只推自己的分支：`git push -u origin <自己的分支>`。
- 每推一次 `ios/**`，Mac 上就编一次（十来分钟，排队）：攒够一块再推。推完看一次 CI（`gh api "repos/yujielab/cuven--/actions/runs?branch=<分支>&per_page=3"`，用 Monitor 或后台命令等，不要干等着轮询），编不过就修。
- 全部做完、CI 编过以后，用 `mcp__claude-code-remote__send_message` 发给 `session_01GV2vmLHpzRMWM852S2uzNW`：分支和提交号；做了哪几条、没做哪几条和原因；跑了哪些检查、结果；
  在别人的文件里插了哪几处；「要重录」的有哪几条；要写进 README 的一两句；没把握的地方。写短。
- 卡住了、发现任务书写错了、要动别人的文件较多：也发一条给主会话，接着做别的，不要停下来等。
