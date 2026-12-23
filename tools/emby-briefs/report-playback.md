# 调查报告：播放、字幕、章节

每条：[today] 现在的样子，[evidence] 怎么量出来的，[fix] 建议怎么改，[files]，[requests] 多几个请求，[risk]。ok 开头的是核过没问题的，?: 是没核到的。
行号是改公共底子以前量的，可能差几十行。

ok: 4.10.3、4.8.11、4.7.14 打开 MKV、MP4 都通：App 真代码先问 PlaybackInfo，再读 1～4 小段文件就能放。DirectStreamUrl 是相对地址、绝对地址、要自己带令牌（AddApiKeyToDirectStreamUrl）的都对，别处的地址不带令牌。
  ok: 只给 DirectStream、只给转码、几份里第一份是坏的，走的路都对（用代理改 4.10 的回应实跑）。没有转码权限的账户照样放原文件。
  ok: .strm 指向网盘直链（有没有扩展名、302、本地路径）三个版本都当普通文件给，能放。
  ok: 转码那条路三个版本都通：画面、文字字幕都有；停着超过一分钟再放，分段照给；关掉后 2 秒内服务器上的 ffmpeg 就没了。
  ok: 平常的上报是对的：位置、看过（到 90% 左右）、播放次数都记上；打开又马上关，不会冲掉原来的进度。间隔 10 秒，和官方网页端一样。
  ok: App 被挂起、停很久：服务器约一分钟后自己收掉会话并记下位置，接着放时恢复得回来。
  ok: 内嵌的文字字幕、图形字幕由本机从文件里读，不向服务器要；强制字幕标了 FORCED（看代码）。
===== must | 放下载好的片子，进度记不到服务器上；断网看的也不补报
  [today] 4.8、4.10 上放下载好的片子，服务器不记进度、不算看过，还每 10 秒收到一个出错的请求。断网时看的，连上以后也不补。
  [evidence] App 真代码下载一部、放本机那一份再上报：4.10.3、4.8.11 的 Playing、Progress 都回 400（Value cannot be null, key），Stopped 回 204 但位置还是 0，服务器日志里每条留一段出错堆栈；4.7.14 记得上。差在没带 PlaySessionId：ExternalCopy.swift:138 没给，EmbyClient+Stream.swift:202 就不写。自己编一个编号，三个版本都记上。断网时 :224 的 try? 直接丢掉。POST /Sync/OfflineActions 一次报两部，三个版本都记上位置、看过和日期，不要 Premiere。
  [fix] 一、没有会话编号的，每放一次编一个 UUID 当 PlaySessionId。二、报不上去时把「影片、位置、时间」记在本机，每部只留最后一条。连上后用一个 GET Items?Ids=… 看 LastPlayedDate，服务器上更新的不报，剩下的用一个 POST /Sync/OfflineActions（Type=PlayedItem、Date、PositionTicks）一次报完。Jellyfin 没有这个接口，每部补一条 Stopped 就记得上（12.4 试过）。
  [files] ["ios/Cuven/External/EmbyClient+Stream.swift", "ios/Cuven/External/ExternalCopy.swift", "ios/Cuven/External/ExternalPlayback.swift"]
  [requests] 放的时候 0 个；断网后第一次连上 2 个，几部都一样。
  [risk] 这个接口不比新旧：补报前不看服务器上的时间，会把别的设备上更新的进度盖回去（试过）。
===== must | 看的不是第一个版本时，进度记到了别的条目上
  [today] 一部片有 4K 和 1080p，看完第二个版本，服务器片库里这部还是「没看过」，别的客户端点开也没有进度。
  [evidence] App 真代码接 4.10.3、4.8.11：放第二个文件时上报的 ItemId 是 28（版本自己的），片库里列的是 27。看完后 28 算看过、27 没有；看到一半时「继续观看」里冒出来的是 28。改成报 27 加那个版本的 MediaSourceId，27 就记上了。4.7.14 几个版本共用一个编号，没有这个问题。代码：EmbyClient+Browse.swift:381，EmbyClient+Stream.swift:36、48、204。
  [fix] 上报用片库里那个条目的编号（ExternalFile.key 里「~」前面那一段），MediaSourceId 照旧写正在放的版本。取流、取字幕的地址仍用版本自己的编号。ExternalStream 加一个上报用的编号，下载的那一份（ExternalCopy）也存下来，旧的没有就照原来的。
  [files] ["ios/Cuven/External/EmbyClient+Stream.swift", "ios/Cuven/External/ExternalModels.swift", "ios/Cuven/External/ExternalSource.swift", "ios/Cuven/External/ExternalCopy.swift"]
  [requests] 0 个。
===== must | 没有「跳过片头 / 片尾」
  [today] 服务器给的片头片尾标记没读，播放器里也没有这个按钮。
  [evidence] 在自己三台的库里写进标记再问：4.10.3 的 PlaybackInfo，MediaSources[].Chapters 直接带 StartPositionTicks 和 MarkerType（IntroStart、IntroEnd、CreditsStart）；4.8.11、4.7.14 的 PlaybackInfo 没有，GET /Users/{uid}/Items/{id}（6～8 KB）有。官方网页端读的也是这几个名字，按钮显示到片头结束前 2 秒。片头检测要服务器 4.7 以上加 Premiere（Emby 帮助页）。系统播放器的 contextualActions 只有 tvOS、visionOS（苹果文档），iOS 要自己放按钮。
  [fix] EmbySource 解出 Chapters 放进 ExternalStream；4.7、4.8 的剧集开播后补一个 GET。按钮照 WatchChromeButton 的做法加在播放器 view 右下、系统控件上方，半折面板和 3D 画面各挂同一个。用 addBoundaryTimeObserver 在起点淡入、终点前 2 秒收起，跳了位置再对一次。点了直接 player.seek：一起看会当成本人拖进度，全房间一起跳（WatchParty.swift:1716）。到 CreditsStart 且有下一集时写「下一集」。Jellyfin 的 HasSegments 为真才问 /MediaSegments/{id}。
  [files] ["ios/Cuven/External/EmbyClient+Wire.swift", "ios/Cuven/External/EmbyClient+Stream.swift", "ios/Cuven/External/ExternalModels.swift", "ios/Cuven/Core/Player.swift", "ios/Cuven/UI/WatchPartyViews.swift", "ios/Cuven/UI/PlayerTabletop.swift", "ios/Cuven/UI/Player/ParallaxPlayer.swift", "ios/Shared/L10n/L10n.en.json"]
  [requests] 4.10：0 个；4.7、4.8：每集 1 个；Jellyfin：有标记的每集 1 个。
  [risk] 位置和显隐要在折起、半折、展开的真机上看。
===== must | 取不到的字幕，每一段都重新去要
  [today] 外挂字幕被删了、服务器回空的或 404 时，整部片放多久就要多久。
  [evidence] App 真代码接 4.10，中间加代理数请求：字幕 404 时 20 段发了 60 个，回 200 但是空的时 20 段发了 20 个。约 6 秒一段，两小时的片就是 1200～3600 个。真会碰到：字幕文件从磁盘上删掉以后，三个版本都照样列着它，取回来是 200、0 字节。代码：ExternalReel.swift:675、ExternalRelay.swift:271 把空的清掉下次再取，ExternalReel.swift:685 每次最多试 3 遍。
  [fix] 回来是空的、403、404、410：这次播放记成「没有」，不再要。429、5xx、断线：整部片总共再试 3 次，隔 5、30、120 秒，有 Retry-After 就照它的。两处（本机换封装、转发转码）用同一套。
  [files] ["ios/Cuven/External/ExternalReel.swift", "ios/Cuven/External/ExternalRelay.swift"]
  [requests] 比现在少：坏的字幕从每段 1～3 个，变成整部最多 4 个。
===== must | MP4 开播前把外挂字幕一次全要
  [today] MP4 旁边有几条外挂字幕就同时要几条（最多 20 条）。服务器慢的时候开播多等好几秒。
  [evidence] App 真代码接 4.10，放 MP4 加 12 条外挂字幕：平时开播前发 12 个字幕请求；每条慢 3 秒时等了 8.1 秒才开播，12 条只来得及要 9 条；回 429 时 2.9 秒里发了 42 个，404 时 39 个。代码：ExternalSubtitles.swift:14 先取没写语言的 8 条、最多等 4 秒，:45 再取前 20 条、最多等 5 秒，每条还各试 3 遍。MKV 只先取没写语言的那几条，其余选中才取。
  [fix] 先取要默认显示的那一条（RemuxPlaylist.preferredSubtitle 挑），再按简、繁、英、其他的顺序两条两条取，总共最多等 4 秒，没赶上的这次不列。取不到的不重试，遇到 429、5xx 就停。没写语言的只先看 2 条。
  [files] ["ios/Cuven/External/ExternalSubtitles.swift", "ios/Cuven/External/ExternalReel.swift"]
  [requests] 平时一样多，但不再一齐发；服务器出错时从每条 3 个减到总共 2 个左右。
===== must | 同时播放数超限、没有可放的流：话说错了，还自动重试
  [today] 同时播放的设备超了，App 自动重连 4 轮、约 18 秒后说「尝试次数过多。请过几分钟再试。」没有可放的流时说「此影片已从服务器移除。」
  [evidence] 用代理把 4.10 的回应改成三种 ErrorCode，App 真代码认成：RateLimitExceeded → 429，NoCompatibleStream → 找不到，NotAllowed → 没有权限（这个对）。官方网页端的说法：RateLimitExceeded 是「您的账户已超出…最大流传输限制」，NoCompatibleStream 是「当前没有兼容的流」。429 不算定局（ExternalText.swift:47），Player.swift:1494 隔 0.5、2、5、10 秒各重来一轮。直接取和转码都不给时，App 仍去取 /Videos/{id}/stream.mkv?static=true（EmbyClient+Stream.swift:39）。
  [fix] pick() 把这两个各认成一种错，都算定局：马上说，不自动重试。文案：「此账户同时播放的设备已达上限。请先在其他设备上停止播放。」「服务器没有可播放的版本。请稍后再试。」直接取和转码都不给时，照服务器的答复停下，不再硬取原文件。
  [files] ["ios/Cuven/External/EmbyClient+Stream.swift", "ios/Cuven/External/ExternalModels.swift", "ios/Cuven/External/ExternalText.swift", "ios/Shared/L10n/L10n.en.json"]
  [requests] 少 4 轮，每轮 1～2 个 PlaybackInfo。
===== should | 每次打开都多问一遍转码
  [today] 本机放得了的片子，打开时也问一次「转码给我什么」，关掉时再叫服务器停一个没开始的转码。
  [evidence] 代理日志：每放一部有 2 个 PlaybackInfo，关掉时有 1 个 DELETE /Videos/ActiveEncodings，没转码也发。代码：EmbyClient+Stream.swift:21–33 两次一起问，:225 只看有没有转码地址。没有转码权限的账户第二次从来拿不到地址（三个版本都是），登录时给的 Policy 里已经写着 EnableVideoPlaybackTranscoding=false。
  [fix] 先只问原文件。本机放不了、光盘、服务器不让直接取，或放坏了要请服务器转码时，再问转码；Policy 里不让转码的不问。DELETE 只在真放了转码那一份时发。canConvert 改成看 Policy，真要用时再取地址。
  [files] ["ios/Cuven/External/EmbyClient+Stream.swift", "ios/Cuven/External/ExternalStore.swift", "ios/Cuven/External/ExternalPlayback.swift"]
  [requests] 每放一部少 2 个；要转码的还是 2 个。
  [risk] 要转码的片子打开时多等一个来回。
===== should | 被限流（429）时密集重试，最后还请服务器转码
  [today] 放到一半服务器回 429，App 不看它说要等多久，6 秒里试 6 次就断开重连；一直不行还会改成请服务器转码。
  [evidence] App 真代码接 4.10，代理回 429 加 Retry-After: 30：要一段画面，5.7 秒里发了 6 个请求，接着给播放器 503。代码：ExternalReader.swift:213 隔 0.3、0.8、1.6、3 秒；Player.swift:1505 起，4 轮重连用完后，只要这部有转码地址就请服务器转码，不分是不是限流。EmbyClient.swift:194 已经会读 Retry-After，读文件这边没有。
  [fix] 读文件遇到 429、503：有 Retry-After（30 秒以内）就等那么久，没有就隔 2、5、10 秒，最多 3 次，这段时间放已经缓冲的画面。重连用完时，错是 429、5xx、断线的不请服务器转码，直接说服务器忙。
  [files] ["ios/Cuven/External/ExternalReader.swift", "ios/Cuven/External/ExternalReel.swift", "ios/Cuven/Core/Player.swift"]
  [requests] 比现在少。
===== should | 放完以后又报了一遍
  [today] 每放完一部，服务器的播放次数加 2，后台还闪一下「正在播放」。
  [evidence] 照 App 的次序，用它自己的 report() 重放：放完先报 Stopped，接着关播放器或换下一集时 saveProgress 又报 Playing、再报 Stopped。三个版本的 PlayCount 都变成 2，多出 3 个请求（Playing、Stopped、DELETE）。代码：Player.swift:2213 之后，2285 或 896 又走到 2182；ExternalPlayback.swift:181 见 reporting 空了，就当成新开一次。
  [fix] ExternalPlayback 的会话记一个「放完报过了」：再来的位置离片尾不到 2 秒就不报；人拖回去重看才算新的一次。
  [files] ["ios/Cuven/External/ExternalPlayback.swift"]
  [requests] 每放完一部少 3 个。
===== should | 上报没带选了哪条音轨、字幕
  [today] 用户在官方客户端给一部片选好的音轨、字幕，用 App 看一次就被服务器忘掉；后台也看不到在听哪条。
  [evidence] 三个版本都一样：带 AudioStreamIndex、SubtitleStreamIndex 上报后，服务器记住，换一台设备问 PlaybackInfo，DefaultAudioStreamIndex、DefaultSubtitleStreamIndex 就是选的那两条；接着放一次、不带这两项，又变回原来的。App 的上报（EmbyClient+Stream.swift:204）没有这两项。
  [fix] Playing、Progress 加上这两项。编号从 PlaybackInfo 的 MediaStreams 来：第几条音轨对第几条 Audio，字幕同理，外挂字幕用它自己的 Index；认不准就不写。挑哪条仍由 App 自己的首选语言定（TrackPrefs），不改。
  [files] ["ios/Cuven/External/EmbyClient+Stream.swift", "ios/Cuven/External/ExternalPlayback.swift", "ios/Cuven/Core/Player.swift"]
  [requests] 0 个。
===== should | 靠服务器转码的片子只有一条音轨
  [today] 服务器挑了哪条就是哪条，App 里没得选。
  [evidence] 转发出来的主列表只有 1 条音轨。PlaybackInfo 同时带 MediaSourceId 和 AudioStreamIndex=2、3 时，三个版本都换过去了（把分段解出来核对过声音）；不带 MediaSourceId 就不理。只改转码地址里的 AudioStreamIndex 也行。带 StartTimeTicks 的，地址里就写着起点。用户在 Emby 里设了首选语言的，服务器会照着挑。
  [fix] 问转码的那次 PlaybackInfo 带上 MediaSourceId、按 App 首选语言挑的 AudioStreamIndex、续播位置 StartTimeTicks。播放中要换的，在半折面板的音轨名单里列出 MediaStreams 的音轨，选了就停掉旧的（DELETE ActiveEncodings），用新编号重开，回到原来的位置。
  [files] ["ios/Cuven/External/EmbyClient+Stream.swift", "ios/Cuven/External/ExternalPlayback.swift", "ios/Cuven/External/ExternalRelay.swift", "ios/Cuven/UI/Player/PlayerPanelData.swift"]
  [requests] 打开时 0 个；换一次音轨 2 个，加重新取列表。
===== should | 外挂的图形字幕（.sup）看不了，4.8 上还多出一条空的
  [today] 外挂 .sup 在菜单里没有；4.8 上有，选了却没有字。
  [evidence] 4.8.11 把外挂 .sup 报成 IsTextSubtitleStream=true，App 按 srt 去要，回 200、0 字节，还会引出「每一段都重新去要」。4.10.3 报 false，App 不列；4.7.14 根本不给外挂 .sup。4.10、4.8 的 …/Stream.sup 能取回原样的 PGS。文件里自带的 PGS 本机已经会认成文字（Engine/EngineCaptions.swift），只是没接外挂的。代码：EmbyClient+Stream.swift:185–193。
  [fix] format() 先看编码名：sup、pgssub、dvdsub、dvbsub 一律不当文字，4.8 那条空的就没了。再把外挂 .sup 接进 EngineCaptions：人选了这一条才取 Stream.sup，拆成一张张图交给它认。整部的可能有几十 MB，现在 12 MB 的上限（ExternalReel.swift:688）要放宽。
  [files] ["ios/Cuven/External/EmbyClient+Stream.swift", "ios/Cuven/External/ExternalReel.swift", "ios/Cuven/External/Engine/EngineCaptions.swift"]
  [requests] 选了才 1 个。
===== should | 没有章节
  [today] 服务器给的章节名字和时刻没读，播放器里也没有挑章节的地方。
  [evidence] 章节和片头标记是同一份数据，来处一样。苹果文档：HLS 主列表写一行 EXT-X-SESSION-DATA（com.apple.hls.chapters，指向一份 JSON），iOS、tvOS、macOS 都收；AVPlayerViewController 在片源里找到章节，会自己给出挑章节的界面。navigationMarkerGroups 只有 tvOS。章节图默认不生成；打开以后 /Items/{id}/Images/Chapter/{n}?maxWidth=320 一张约 8～10 KB。
  [fix] 本机给播放器的主列表（RemuxPlaylist、ExternalRelay）加这一行，JSON 由本机给，只写名字和时刻，不取章节图。半折面板的 Touch Bar（PlayerToolbar.swift:22）加一颗「章节」，点开是名单，选了就跳。真机上系统播放器不显示的话，就只留半折面板这一处。
  [files] ["ios/Cuven/External/Remux/RemuxPlaylist.swift", "ios/Cuven/External/ExternalRelay.swift", "ios/Cuven/External/ExternalReel.swift", "ios/Cuven/UI/Player/PlayerToolbar.swift", "ios/Cuven/UI/Player/PlayerViewModel.swift", "ios/Shared/L10n/L10n.en.json"]
  [requests] 0 个（4.7、4.8 和「跳过片头」共用那 1 个）。
  [risk] 原样放的 MP4 不是 HLS，加不了这一行。
===== should | 分成几段的片只放第一段
  [today] cd1、cd2 这种片，放完第一段就当整部看完了，后面的段看不到。
  [evidence] 自己三台放 …-cd1、…-cd2：条目 PartCount=2，PlaybackInfo 只给第一段，时长也只是第一段的。GET /Videos/{id}/AdditionalParts 回第二段，有自己的 Id、时长、进度；第二段能单独问 PlaybackInfo、单独记进度，不进「继续观看」。App 代码里没有 PartCount、AdditionalParts。
  [fix] 取条目时 Fields 加 PartCount。大于 1 的，点播放时发一个 AdditionalParts，把后面几段排进播放队列，像接下一集那样接着放；放完最后一段 App 才算看完。
  [files] ["ios/Cuven/External/EmbyClient+Browse.swift", "ios/Cuven/External/EmbyClient+Wire.swift", "ios/Cuven/External/ExternalStore.swift", "ios/Cuven/Core/Player.swift"]
  [requests] 只有分段的片，点播放时 1 个。
===== should | .strm 指向 m3u8 的，本机不放
  [today] 只能请服务器转码；没有转码权限的账户看到「此设备不支持这部影片的格式。」
  [evidence] 三个版本都回 Container=hls、SupportsDirectPlay=true、SupportsDirectStream=false、没有 DirectStreamUrl，Path 就是那个 m3u8 地址。App 去取 /Videos/{id}/stream.hls?static=true，拿到的是列表的文字，认不出格式，只好转码。
  [fix] Container 是 hls、Path 是 http(s) 地址的，经 ExternalRelay 把 Path 直接转给播放器：不带服务器的令牌，带上 RequiredHttpHeaders。连不上再请服务器转码。
  [files] ["ios/Cuven/External/EmbyClient+Stream.swift", "ios/Cuven/External/EmbyClient+Wire.swift", "ios/Cuven/External/ExternalPlayback.swift"]
  [requests] 对 Emby 少 1 个取文件的。
===== skip | 拖动进度条时的预览图
  [today] 没有预览图。
  [evidence] 三个版本都有 /Videos/{id}/index.bif?Width=320：12 分钟的片 703 KB（10 秒一张），两小时约 7 MB；/Items/{id}/ThumbnailSet 给时刻和图的编号。默认不生成（ThumbnailImagesIntervalSeconds=-1），要管理员打开。苹果文档里没找到给 iPhone 系统播放器塞预览图的接口。
  [fix] 不做。服务器默认不生成；系统播放器放不进自己的图，只有半折面板用得上，为它每部多取几 MB 不值得。
  [requests] 0 个。
===== skip | 服务器发来的消息和遥控（WebSocket）
  [today] 后台看得到 App 在放什么，不能遥控，发来的消息也收不到。
  [evidence] 三个版本的会话列表里，App 的 SupportsRemoteControl=false，SupportedCommands 是空的。要收得一直连着 /embywebsocket，再报 /Sessions/Capabilities/Full。/Sessions/Playing/Ping 三个版本都回 204。
  [fix] 不做。每个人一直挂一条连接，对限流的服务器是负担；App 进后台就断，收不全。Ping 也不用：转码那条路停着超过一分钟再放，后面的分段照样给。
  [requests] 0 个。
===== skip | RequiresOpening / OpenToken / RequiredHttpHeaders
  [today] App 不认这几项。
  [evidence] 三个版本上，本地文件和各种 .strm 都回 RequiresOpening=false、RequiredHttpHeaders 是空的。用代理改成 RequiresOpening=true、不给地址，App 会去取 /Videos/{id}/stream.mkv；给了 RequiredHttpHeaders，App 取文件时没带。
  [fix] 不做 /LiveStreams/Open 和 Close：App 只列电影和剧集，没见过片库里的文件要这样开。以后接直播再做。RequiredHttpHeaders 在做 .strm 那条时顺手解出来带上。
  [requests] 0 个。
===== skip | 外挂的 VobSub（.idx + .sub），转码那条路上的图形字幕
  [today] 都看不到。
  [evidence] 4.10、4.8 的 …/Stream.dvdsub 只给 .sub 里的图，.idx（调色板、尺寸）取不到，4.7 回空的。转码那条路，图形字幕只能请服务器烧进画面。
  [fix] 不做。外挂 VobSub 少见，缺了调色板颜色不对；烧字幕要服务器把整部重新编码，换一条还得重来。本机放的片子，文件里自带的 PGS、VobSub 已经能认。
  [requests] 0 个。
===== skip | 停很久时，后台看不到 App 在放
  [today] 停着超过约一分钟，服务器后台就把这一条收掉了。
  [evidence] 直连时暂停只报一次（Player.swift:1161）。三个版本都在 60～70 秒后收掉会话，位置已经记下；接着放，报一条 Progress 就恢复，位置也对。
  [fix] 不做。进度不丢，只是后台少显示一会儿；为它停着也定时发请求不值得。
  [requests] 0 个。
  ?: 三种 ErrorCode 是用代理改回应试的：同时播放数限制要 Premiere（Emby 功能表），本机免费的服务器设了 SimultaneousStreamLimit=1、EnableMediaPlayback=false 都拦不住。超限时，打开时同时发的 2 个 PlaybackInfo 会不会算成两路，也没法试。
  ?: 片头片尾标记是手工写进库里的（三个版本都读得回来，名字和官方网页端代码一致），没有用真的片头检测跑过（要 Premiere）。
  ?: iPhone 的系统播放器会不会显示 com.apple.hls.chapters 的章节：苹果文档没写明 iPhone，也有人说看不到，要真机试。
  ?: Jellyfin 的 /MediaSegments/{id}：接口、字段（Type、StartTicks、EndTicks）和 HasSegments 看过，回的一直是空的，没见过真数据；10.8 没有这个接口。Intro Skipper 插件的 /Episode/{id}/IntroTimestamps 没装插件，没试。Trickplay 只看了接口说明。
  ?: 自动重连的轮数、秒数，限流后转去请服务器转码，是看代码得出的，没在真机上数。
  ?: 字幕取得很慢时，系统播放器会不会连画面一起等，没试。
  ?: 关着字幕时上报 SubtitleStreamIndex 写 -1，服务器记成什么，没试。
  ?: 光盘镜像、BDMV 文件夹没有试。
  ?: 「跳过片头」按钮在系统控件旁边的位置，折起、半折、展开的样子，只能在真机上看。
