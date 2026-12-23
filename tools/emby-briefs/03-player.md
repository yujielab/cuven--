# 3 播放器界面：跳过片头片尾、章节、分段的影片、排队

依据：`report-playback.md`（「没有跳过片头 / 片尾」「章节」）、`report-library.md`（CD1 / CD2）。取流、上报归会话 1，字幕、章节写进列表归 2，一起看归 10。

## 必做

1. **补问标记**：新文件 `External/EmbyClient+Chapters.swift`：`func chapters(of item: String, source: String?) async throws -> [ExternalChapter]`。
   Emby 4.10 取流时就有（`ExternalStream.chapters`，不用再问）；4.7 / 4.8 开播以后 `GET /Users/{uid}/Items/{id}`（带 `Fields=Chapters`，取对应那一份的）；Jellyfin 只有 `HasSegments` 为真才问 `/MediaSegments/{id}`（10.10 起才有这个接口，别的版本不问）。
   只在放的时候问一次；失败就当没有。拿到的章节交给 `ExternalPlayback.setChapters(_:)`（会话 2 写；还没有就先留一行注释过的调用，汇报里写明）。
2. **按钮**「跳过片头」「跳过片尾」：照 `WatchChromeButton` 的做法放在播放器画面右下、系统控件上方；半折的面板（`PlayerTabletop`）和 3D 画面（`ParallaxPlayer`）各挂同一个。
   - `addBoundaryTimeObserver` 在起点淡入、终点前 2 秒收起；拖了进度、换了速度再对一次；进度条拖在片头中间也要出来。
   - 系统控件藏起来时按钮照样在（几秒后淡一些），不挡字幕。折起、半折、展开、iPad、横竖屏位置都要对。
   - 点了直接 `player.seek`（一起看会当成本人拖了进度，全房间一起跳：见 WatchParty 里对 seek 的处理）。旁白读得出来。
   - 到片尾（`credits`）且有下一集：写「下一集」，点了走现有的换集；没有下一集的写「跳过片尾」，点了到最后（等于放完）。
   - 没有标记的一概不出按钮；自己片库的片子不受影响。片头长得不像话的（比如 > 5 分钟、终点在起点前）当没有。
3. **一部片分成几个文件（CD1 / CD2）**：`ExternalMovie.parts > 1` 的，点「播放」时问一次 `/Videos/{id}/AdditionalParts?UserId=`（函数也放在你的新文件里：`func parts(of item: String) async throws -> [ExternalFile]`，第一段是自己，按文件名排），
   第一段当 `PlayRequest`，其余排进队列，放完接着放；这几段不受「自动播放下一集」开关管，之间不出「下一集」的倒数。「继续播放」要看几段里哪一段有进度；最后一段放完才算看完。4.8 上主条目可能是第二段，要按文件名重排。
4. **章节菜单**：有两个以上章节的，`PlayerToolbar` 里加「章节」（照旁边几颗钮的写法），列出名字和时间，点了跳过去；正在放的那一章打勾。`MarkerType` 是片头片尾的不列。没有名字的写「第 n 章」。

## 能做就做

- 外接剧集放完最后一集、服务器上下一季有的：接着下一季第 1 集（现在到季末就停；问一次 `episodes`，已经取过的不再问）。
- 画中画、投到电视上时按钮不出来，回来以后对一次。

## 测

`ONLY=misc|external|watch node tests/ios.mjs`；标记的算法（什么时候出、什么时候收、几种坏数据）写成不依赖界面的函数，放进 `tests/emby/offline.swift` 或 `tests/ios/*.mjs` 里测。真的服务器：`emby47`、`emby48`、`emby`、`jellyfin` 各问一次章节（库里没有标记的，用管理员账号改 `Chapters` 或直接写数据库，见报告里的办法）。
