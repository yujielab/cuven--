# 2 字幕、音轨

依据：`report-playback.md`（V4、V5、字幕、多音轨、章节、m3u8 各条）。取流的主干（`stream()` `playback()` `pick()` `report()`）归会话 1，不要改它们；要多问一次的，自己另写函数。

## 必做

1. **取不到的字幕每一段都重新要**（ExternalReel 约 675、685 行，ExternalRelay 约 271 行）：回空的、403 / 404 / 410 → 记住「这条没有」，不再要；429 / 5xx → 最多再要 3 次，隔 5 / 30 / 120 秒（429 照 Retry-After）。每条字幕同一时刻只有一个请求。
2. **MP4 的外挂字幕打开时一口气全取**（ExternalSubtitles 约 14、45 行）：改成默认那条先取，一次两条，最多等 4 秒，等不到先放起来、后面接着取；不重试。
3. **图形字幕的外挂（.sup）**：`format()` 先看编码名（`pgssub`、`hdmv_pgs_subtitle`），给 `Stream.sup`；选中了才取，交给现有的认字（`CaptionReader` / `PGSText`）。VobSub 的外挂不做。
4. **服务器转码时换音轨**：现在转码那份只有一条声音。选别的音轨时带 `MediaSourceId` + `AudioStreamIndex` + `StartTimeTicks` 再要一份，从当前位置接上。音轨菜单里列出服务器说的全部音轨。`ExternalRelay` 里做；要问服务器的函数放新文件 `External/EmbyClient+Convert.swift`。
5. **章节**：把 `ExternalStream.chapters`（kind 是 chapter 的）写进主列表：`EXT-X-SESSION-DATA`，`DATA-ID="com.apple.hls.chapters"`，JSON 由本机代理给。4.10 取流时就有；4.7 / 4.8、Jellyfin 由会话 3 开播后补问，留一个函数让它把章节放进来（名字 `ExternalPlayback.setChapters(_:)`，你写）。
6. **.strm 指到 m3u8 的**：`Container` 是 hls、`Path` 是 http 的，走 `ExternalRelay` 转发那份列表：不带令牌，带服务器说的 `RequiredHttpHeaders`；自适应的主列表、相对地址、`EXT-X-KEY` 都要对。

## 能做就做

- 外挂字幕的语言、名字（「简体&英文」「繁中 特效」「commentary」「SDH」）认得更全；两条名字一样的分得开。
- 转码那份里带上文件内嵌的文字字幕（现在只有外挂的）时，默认和强制的标记对。
- 杜比视界 / HDR 的片子转码时字幕时间对得上。

## 注意

- 外接影片的字幕要由 Cuven 代取、清洗（已经做好：`ExternalStore+Online.swift`、`SubtitleClean.swift`）。`SubtitleClean.swift` 和库里 `Stream_v25.js` 的 `subClean` 是同一套规矩的两份：不要单改一边；这次不需要动它。
- 影片字幕不做机器翻译。自家带的外挂字幕在有清洗过的在线字幕时排在后面，写「（备用）」：照现在的来。

## 测

`tests/remux.mjs`、`tests/remux-mp4.mjs`、`tests/emby.mjs`、`ONLY=external node tests/ios.mjs`。加：取不到的字幕只要一次、限流时的间隔、.sup 认得出、章节那份 JSON、换音轨从当前位置接上、m3u8 转发。真的服务器转码一部有两条音轨的（`emby`、`jellyfin`）。
