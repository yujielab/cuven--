# 1 播放底层：取流、上报、读文件

依据：`report-playback.md`、`report-proxies.md`、`report-login.md`；试做的改动 `proto-reader.diff`（先读它，多数能直接用）。
字幕、转码的声音选择归会话 2；片头片尾归 3；断网补报的存与发归 4；下载接口归 7；登录归 6。

## 必做

1. **PlaySessionId**：4.8 / 4.10 没有它回 400。没有会话编号的（下载好的那份、strm），每放一次编一个 UUID。
2. **报片库里那个条目**：上报的 ItemId 用 `ExternalFile.key` 里「~」前面那一段，MediaSourceId 写正在放的版本；取流、取字幕的地址仍用版本自己的编号。`ExternalStream` 加一个上报用的编号，下载的那份（`ExternalCopy`）也存下来，旧的没有就照原来的。
3. **上报带片长**：`report(…, length:)` 参数已经有了，还没用。started、progress 写 `RunTimeTicks`（有限的正数才写；没有就用 `stream.duration`；stopped 不写）。
   `ExternalPlayback.progress` 加 length，`Player.saveProgress` 和暂停那一处都把播放器读到的片长传进来。边转边放的报整部的片长。没有片长的 .strm 报 600 秒就被标成看完，就是缺这个。
4. **上报失败不能悄悄丢**：`report` 已经回错误。`.signIn` → 走 `store.media` 重新登录再报一次；别的失败 → `store.owe(path, item:position:length:began:)`（会话 4 填里面的事；每次开始放记下 began）。
   放完（finished）以后不再报进度。
5. **PlaybackInfo 只问一次**：头一问三种都说能（`anything` 的 DirectPlayProfiles + `conversion` 的 TranscodingProfiles，不带 CodecProfiles）；能直接取就用它；管理员限了码率的（SupportsDirectStream=false、有 TranscodingUrl）照它转码。
   「只要转码的」那一问挪到本机放不了、`canConvert` 要用时再发。.strm、光盘照原来分开问。`ExternalServer.policy?.converts == false` 的不去请求转码。
6. **出错码**：`pick()` 里 `NotAllowed` → `.refused`（除非 `report-login.md` 有别的说法），`RateLimitExceeded` / `PlanLimitExceeded` → `.limited`，没见过的 ErrorCode → `.refused`，都不再自动重试。
   `NoCompatibleStream`：两份报告说法不一样——读原文再定：来源是空的而且条目还在 → `.noStream`；条目没了 → `.notFound`。「既不能直接取、也不给转码」时不要硬去取原文件，报 `.noStream`。
7. **读文件**（`proto-reader.diff`）：停在别人主机上的 401 / 403 / 404 / 410 当成断了一下，再要一次；连着 3 次才 `.server(code)`；自己服务器说的照旧。`open()` 头一次请求加两次重试（1 秒、2.5 秒）。
   直链写在 DirectStreamUrl 里的过期了：`renew` 再问一次 PlaybackInfo（一分钟最多一次）。
8. **限流**：`playback()` 用 `turns: 2`，Retry-After 最多等 10 秒（500 不重试：Emby 拿它表示片子没了）。播放器自动恢复（Player.swift 约 1494–1505）遇到 429 照 Retry-After（≤ 30 秒，没写就 2 / 5 / 10 秒，最多 3 次），429 / 5xx 不转去请求服务器转码。
9. **timeout: 60 被当成没写**（ExternalHTTP 换成 25 秒）：修 `ExternalHTTP`，让它认得真的写了 60 的。
10. `SupportsTranscoding` 是 true 才取 `TranscodingUrl`（先核 Jellyfin：它不写这一项时照旧）。

## 能做就做

- 只有真的转过码的才发 `DELETE /Videos/ActiveEncodings`；正在播放的时候，暂停超过一分钟的，服务器的会话还在不在（报告里核过，别弄坏）。
- PlaybackInfo 的地址带 `UserId`；Emby 的请求带全 `X-Emby-Client / Device-Name / Device-Id / Client-Version / Token`（反代认它们；Jellyfin 不加）；`MediaSourceId` 的大小写照官方写法。交给 Cuven 后台的地址去掉别人主机上的 `api_key`（现在怎么交见 `ExternalStore+Online.swift`）。
- Playing / Progress 带 `AudioStreamIndex`、`SubtitleStreamIndex`（播放器换了音轨、字幕时跟着变；没有对应的写 -1）。
- 服务器无视 Range 给整份时，不再白等 300 毫秒。没有 MediaSources 的集按条目编号照放。

## 测

`tests/emby/offline.swift` 加：没会话编号的上报、第二个版本报的编号、片长、一次问的几种回应（能直接取、限码率、不许转码、各种 ErrorCode）。读文件那几条照 `tests/external.mjs` 的做法（要先编 CuvenVx，太重的话在本机起个假反代、用 `$OUT/app` 真跑也行）。
真的服务器：4.10、4.8、4.7 各跑一遍（放、停、看另一个客户端的「继续观看」）。
