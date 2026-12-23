# 调查报告：观看状态互通

每条：[today] 现在的样子，[evidence] 怎么量出来的，[fix] 建议怎么改，[files]，[requests] 多几个请求，[risk]。ok 开头的是核过没问题的，?: 是没核到的。
行号是改公共底子以前量的，可能差几十行。

ok: 上报：App 的 report 在本机三个版本（4.10.3、4.8.11、4.7.14）上跑过，开始、进度、停止都收，同一账号的别的客户端能看到位置；过了 90% 服务器自动算看完。刚打开报 0、没放起来就关，都不会冲掉旧位置（这一句是用同样的正文从 Python 试的）。
  ok: 一部片的几个版本共用一份进度；同一 TMDB 编号的片在两个库里也共用（三个版本都是）。同一集在两个库里：4.8、4.10 共用，4.7 各记各的。
  ok: 详情页接着放上次看的那个版本、那一处；主页「继续观看」、半折面板、小组件都读 AppModel.continueWatching，记录并进去就都有（只读了代码）。
  ok: 外接影片的进度、想看不传到 Cuven 账户；换 Cuven 账户时本机的会清掉（只读了代码：Stores.swift:155、175、309）。
  ok: 下载、同步、分享等权限都关掉的普通用户，下面用到的接口都能用；服务器设成 UTC+8 时，返回的时间照样是 UTC（4.10、4.7 试过）。
===== must | 服务器上的进度从不读回来
  [today] 在电视或别的客户端上看到一半、看完一集，App 的「继续观看」里什么都没有，只有 App 自己放过的。
  [evidence] 代码里没有一处请求 Items/Resume，也没有解 UserData；列表都写死 EnableUserData=false（EmbyClient+Browse.swift:186、223、239、303）。用 App 的真代码跑：电视端看了 20% 的片、看完一集剧，App 更新片库后记录还是 0 条，三个版本一样。服务器的 /Users/{u}/Items/Resume 一个请求就给全：看到一半的，加上每部剧的下一集（跨季也接得上）；1 万条目的库取 30 条约 10 KB、25 毫秒。
  [fix] 新文件 EmbyClient+State.swift，ExternalStore 加 pullState。打开 App、下拉刷新、打开服务器那一页时拉；回到前台也拉（播放器没开、离上次 60 秒以上，挂在 CuvenApp.swift:419：appBecameActive 隔 10 分钟才动）。参数：IncludeItemTypes=Movie,Episode、MediaTypes=Video、Limit=30、EnableTotalRecordCount=false、EnableImages=false、Fields=UserDataLastPlayedDate（4.8、4.10 不点名就不给时间）。草稿在 tools/emby-briefs/proto-state.swift.txt，三个版本各 31 项跑通，没进仓库。
  [files] ["ios/Cuven/External/EmbyClient+State.swift", "ios/Cuven/External/EmbyClient+Wire.swift", "ios/Cuven/External/ExternalStore.swift", "ios/Cuven/Core/Stores.swift", "ios/Cuven/App/CuvenApp.swift"]
  [requests] 平时 1 个。有不认识的片子 +1（Ids 一次问回）；有新的「下一集」+1（最近看完的 30 集，拿时间）；本机有、列表里没了的 +1。最多 4 个，各约 10 KB。选了几个库的，Resume 每个库 1 个：ParentId 只收一个，逗号连着回 500。
  [risk] 有一条解不出来就跳过那一条，别整份丢掉。
===== must | 两边的进度谁听谁的，还没有规则
  [today] 直接并回来会打架：旧位置盖掉新位置，看完的又冒出来。App 算看完的线是 95%，服务器是 90%。
  [evidence] LastPlayedDate 只在「开始放」那一刻变，进度、停止都不动它（三个版本）；本机的 updated 是停下来的时间，直接比会判反。重看一部看过的：Played=true 而位置大于 0。门槛按库设（默认 90%，下限 2%，4.7 是 3%），普通用户在 4.10、4.7 上读不到。「下一集」没有时间。实跑：92% 关掉的片，App 照列，按下面的规则拉一次就去掉了。
  [fix] 本机没有待补的改动：听服务器。有：拿这次「开始放」的时间和 LastPlayedDate 比，差 5 秒内算同一次；钟差用响应头 Date 校正。位置大于 0 优先于 Played。已看且位置是 0：电影删掉，集记成 100%。位置差 15 秒内不动，免得先后乱跳。下一集的时间，用这部剧最近看完那一集的。写进 PlaybackStore 要用新函数 absorb：update 不收片长是 0 的。按条目编号对，没有 TMDB 编号的一样能对。
  [files] ["ios/Cuven/External/EmbyClient+State.swift", "ios/Cuven/Core/Stores.swift"]
  [requests] 0（含在第 1 条里）
  [risk] 从没进过 Resume 的本机记录，别当成「被拿掉」：服务器上把那个库设成不在首页显示时，Resume 里就没有它（三个版本实测），App 刚看的那部会凭空消失。
===== must | 拉回来的「下一集」、没点开过的剧，主页列不出来
  [today] 就算并进来了，看完一集后的下一集、没在 App 里点开过的剧，也不会出现在「继续观看」。
  [evidence] 用真代码跑，三个版本一样：只有一条位置 0 的下一集，PlaybackStore.continueWatching 不列（Stores.swift:192 要位置大于 30 秒，或这一季有两条以上）。把它改成看了 10 分钟，AppModel.continueWatching 还是不列：清单里只有整部剧 ext:…/tv/30，season(path:) 问「…/tv/30/1」回 nil（Stores.swift:770 只在路径不带季时才退到整部剧）。
  [fix] WatchEntry 加两个可选字段：queued（排着的下一集）、hidden（拿掉了、位置留着），老数据照样解得开；Stores.swift:192 认 queued、不列 hidden。season(path:) 对带季的外接路径也退到 season(ofShow:)。不认识的剧用 titles(ids, brief: true) 一次问回来，当整部剧收进清单，不要一部一部去问有哪几季。
  [files] ["ios/Cuven/Core/Stores.swift", "ios/Cuven/External/ExternalStore.swift", "ios/Cuven/External/ExternalBrowse.swift"]
  [requests] 0（含在第 1 条里）。大库实测收进 30 部以后，下一轮更新不用逐部问季。
  [risk] ExternalBrowse.swift:66 的 put 会丢掉一季都没有的新剧，收这些剧要绕开它。
===== must | 有几个版本的集，拉回来对不上号
  [today] 一并回来就会遇到：同一集有两种清晰度时，详情页写「播放第 1 集」；从主页那张卡点进去放，后面几集排不上、放完不会接着放。
  [evidence] 给一集放 360p、1080p 两份实测。Resume 给的条目是 76；App 自己的分集列表里，4.10 是 77（两个接口选的主条目不一样），4.8 是「76~媒体源」，4.7 一样。按路径找不到，按集号找得到。代码里两处只比路径：WebDetail.swift:664（nextUp）、Player.swift:588（resume 排后面几集）。
  [fix] 并的时候按「季的路径 + 集号」找本机已有的那条，有就沿用它的路径，保住用户选的版本。nextUp、resume、分集卡按路径找不到时，退到按集号找。电影用 ExternalCatalog.movie(条目) 找，忽略 ~ 后面的媒体源。
  [files] ["ios/Cuven/External/EmbyClient+State.swift", "ios/Cuven/UI/WebDetail.swift", "ios/Cuven/Core/Player.swift"]
  [requests] 0
===== must | 没有片长的 .strm，放一下就变成「已看」
  [today] 服务器不知道片长的片子（多是 .strm），App 报第一次进度就被标成看完、位置清零，别的客户端也接不上。
  [evidence] App 的 report 实跑：PlaybackInfo 里没有片长的 .strm，放到 600 秒报一次进度，三个版本都变成 Played=true、位置 0。正文里没有 RunTimeTicks（EmbyClient+Stream.swift:200-224）。带上片长再跑：Played=false、位置 600 秒，服务器也记住了片长。打开时服务器探得到片长的不受影响。已经知道片长的，报错了也不会改掉它（真 6000 秒、报成 3600、放到 3300：不算看完）。
  [fix] report 加参数 length：started、progress 的正文带 RunTimeTicks，用播放器读到的片长，没有就用 stream.duration；stopped 不带（接口没有这一项）。Player.saveProgress（Player.swift:2182）手里已经有 dur，传给 ExternalPlayback.progress 就行；暂停时那一处（Player.swift:1161）也要传，漏了照样会变已看。片长要是有限的正数才带。
  [files] ["ios/Cuven/External/EmbyClient+Stream.swift", "ios/Cuven/External/ExternalPlayback.swift", "ios/Cuven/Core/Player.swift"]
  [requests] 0
  [risk] 边转边放、换封装的那一份，要报整部的片长，别报已经转出来的那一截。
===== must | 没网、登录失效时看的，进度丢了
  [today] 下载好的片子在飞机上看完，或者放到一半令牌作废，服务器那边永远停在旧位置，App 也不提示。
  [evidence] 实跑：放到 200 秒时令牌作废，之后报到 420 秒，服务器还是 200，没有报错；同一时刻 store.media 读片库会自己重新登录、照常。原因：send 用打开那一刻的 client（ExternalPlayback.swift:207），错误被 try? 吞掉（EmbyClient+Stream.swift:224），本机不留底。/Sync/OfflineActions 三个版本都能补（204，时间用给的），但它不比时间，早的会盖掉新的。
  [fix] report 改成交回错误。401：走 store.media 重新登录再报（实跑通过）。别的失败：每个条目留最后一条 {条目, 开始时间, 位置} 落盘。下次拉完以后，先用 Ids 问一次现状，服务器更新的丢掉，剩下的用 OfflineActions 的 PlayedItem 补，一次最多 20 条。服务器没有片长的，OfflineActions 会标成已看，改发 POST /Users/{u}/Items/{id}/UserData（位置、LastPlayedDate），实跑通过。
  [files] ["ios/Cuven/External/EmbyClient+Stream.swift", "ios/Cuven/External/ExternalPlayback.swift", "ios/Cuven/External/EmbyClient+State.swift", "ios/Cuven/External/ExternalStore.swift"]
  [requests] 平时 0；有待补的 +2（问一次、补一次），没有片长的每条再 +1。
  [risk] OfflineActions 里的 MarkPlayed、MarkFavorite 不能用：4.8、4.10 回 400，4.7 回 204 却把片子标成已看。
===== must | 详情页看不到服务器上的已看和进度
  [today] 在别处看过的集没有「已看」，也没有进度条；按钮还是「播放第 1 集」，停在哪一季只看本机。
  [evidence] 季、分集的请求写死 EnableUserData=false（EmbyClient+Browse.swift:186、239），卡片的「已看」只看本机记录（WebDetail.swift:920）。带上以后：24 集从 22.2 KB 变 25.0 KB，耗时不变；季的列表多 0.1 KB，给出每季的 Played、UnplayedItemCount（没有时间）。浏览列表不能带：60 部剧从 4.8 毫秒变 14 毫秒。
  [fix] 只在 seasons(of:)、episodes(show:season:)、titles（取全的那种）打开 EnableUserData，EmbyItem 解出来，ExternalEpisode 加 played、position、at。已看跟着分集列表走，不写进 PlaybackStore，免得一季多几十条。分集卡、nextUp、landing：两边都有的用新的。看过一部分的剧，停在第一个没看完的季；完全没看过的照旧停最新一季。拉回来发现这部剧有变化，就清掉它的 10 分钟分集缓存（ExternalStore.swift:535）。
  [files] ["ios/Cuven/External/EmbyClient+Browse.swift", "ios/Cuven/External/EmbyClient+Wire.swift", "ios/Cuven/External/ExternalModels.swift", "ios/Cuven/External/ExternalStore.swift", "ios/Cuven/UI/WebDetail.swift"]
  [requests] 0（搭在原来的请求里）
  [risk] tests/emby/offline.swift 有几条写死了 EnableUserData=false（458、704、746 行），改季、分集时 704 那条要跟着改。
===== must | 「清除」以后又冒回来，也不能单独移除一张
  [today] 现在「清除」只清本机，也没有单张移除。接上第 1 条以后，清完下一次拉又全回来了。
  [evidence] 实跑：clearAll 以后再拉，2 张卡全回来；记下「清掉的时间」就不回来，之后在别处又看的照样出现。POST /Users/{u}/Items/{id}/HideFromResume?Hide=true 三个版本都回 200：从列表里消失、位置留着，再放就回来；用「下一集」、整部剧的编号也行。
  [fix] HomeContinueMenu（HomeView.swift:485）和「继续观看」那一页的卡，加「从继续观看移除」：外接的发 HideFromResume，本机标 hidden（位置留着，详情页还能接着放），记「条目→时间」；没网先记着，下次补。「清除」（ShelfView.swift:195）给正列着的外接卡各发一个，两个两个发；确认文案补一句：服务器上的只从「继续观看」移除，配英文。拉的时候，开始时间早于那一笔的不收。
  [files] ["ios/Cuven/UI/HomeView.swift", "ios/Cuven/UI/ShelfView.swift", "ios/Cuven/Core/Stores.swift", "ios/Cuven/External/EmbyClient+State.swift", "ios/Shared/L10n/L10n.en.json"]
  [requests] 移除一张 1 个；「清除」= 正列着的外接卡数，最多 20 个。
  [risk] 不要用 DELETE PlayedItems 来清：它会把服务器上的已看、次数一起抹掉。
===== should | 标为已看 / 标为未看
  [today] App 里没有这个操作，在别处看过的剧只能一集集放过去。
  [evidence] POST /Users/{u}/PlayedItems/{id}?DatePlayed=yyyyMMddHHmmss：变已看、位置清零。时间按 UTC 写，服务器在 +8 区也是；写成 ISO 格式回 500。DELETE：清掉位置、次数、时间，收藏不动。编号用整季、整部剧也行，标一整季 1 个请求、3 毫秒。三个版本一样。
  [fix] SeriesEpisodeCard.menu（WebDetail.swift:956）、季的菜单、MovieMenuItems（Motion.swift:196，只给外接的）加「标为已看 / 标为未看」。本机先改再发；发不出去就留到下次用 PlayedItems 重发，不用 OfflineActions。标完清掉那一季的分集缓存，把下一集排上。
  [files] ["ios/Cuven/UI/WebDetail.swift", "ios/Cuven/UI/Motion.swift", "ios/Cuven/External/EmbyClient+State.swift", "ios/Shared/L10n/L10n.en.json"]
  [requests] 每次 1 个，整季也是 1 个
===== should | 几个人共用一个 Emby 账号
  [today] 现在不读，所以没影响。接上第 1 条以后，别人看的会进「继续观看」和主屏幕小组件。
  [evidence] Emby 按用户记状态，不按设备：三个版本的 UserData 字段里都没有设备（接口说明 UserItemDataDto）。实跑时另一台「电视」放的，全都拉了进来，分不出是谁看的。
  [fix] ExternalServer 加可选的 syncsWatching，默认开；ExternalServerView（ExternalServersView.swift:116）加一行开关「同步观看记录」，只给 Emby / Jellyfin。关掉：不读 Resume、不用服务器的已看，去掉拉回来的那些。上报不受它管：服务器靠上报知道有几路在放，不报等于躲它的限制。
  [files] ["ios/Cuven/External/ExternalModels.swift", "ios/Cuven/External/ExternalStore.swift", "ios/Cuven/UI/ExternalServersView.swift", "ios/Shared/L10n/L10n.en.json"]
  [requests] 0
===== should | 换了用户，记录串在一起
  [today] 同一台服务器换一个 Emby 账号登录，前一个人的进度还留着、还能接着放。
  [evidence] 实跑：用第二个用户再添加同一台，服务器编号不变（ExternalModels.swift:109 只用服务器自己的编号算，不看用户名），add 直接替换（ExternalStore.swift:185），前一个用户的外接记录一条没少。换 Cuven 账户会清掉本机全部记录（Stores.swift:175），服务器列表按账户分开存。
  [fix] add 里发现编号相同、userId 不同：删掉这台服务器的外接进度、待补的、清掉的那几笔，再拉一次。待补的文件名带 userId，绝不用甲的令牌补乙的。换 Cuven 账户不用另做：新账户登录后下一次拉就有了；没补完的跟着原账户留着，换回来再补。
  [files] ["ios/Cuven/External/ExternalStore.swift", "ios/Cuven/Core/Stores.swift"]
  [requests] 换用户那一次多拉 1 轮（1～4 个）
===== should | 同一部片出现两三张卡
  [today] 一部片在两个库、两台服务器，或者片库和服务器都有时，「继续观看」里会重复。
  [evidence] 实跑：两个库里各有一份的片，Resume 两份都给，主页出现两张一样的「Long One」，剧也是两张「第 2 集」（4.8、4.10）；按编号合并以后各剩一张。现在 PlaybackStore 只按季的路径去重（Stores.swift:184），AppModel.continueWatching（:658）不去重。
  [fix] 在 AppModel.continueWatching 去重：电影按 TMDB 编号，剧按 showKey 加季，只留最近看的那条；没有编号的电影按路径，剧按名字（showKey 本来就这样）。片库和服务器的进度不互抄，片库的进度也不报给 Emby：两边可能是不同的剪辑，秒数对不上。详情页本来就接着放最近看的那一处。
  [files] ["ios/Cuven/Core/Stores.swift"]
  [requests] 0
===== should | Emby 的收藏看不到，也收藏不了
  [today] 服务器上收藏的片子在 App 里没有入口；外接卡片长按只有「加入想看」，而且只留在这台设备。
  [evidence] GET /Users/{u}/Items?Filters=IsFavorite&Recursive=true&IncludeItemTypes=Movie,Series：60 条 26 KB、8 毫秒。POST / DELETE /Users/{u}/FavoriteItems/{id} 三个版本都立即生效，放片、标已看不影响它。收藏不带时间，分不出两边谁新。
  [fix] ServerView（ServerViews.swift:73）在各个库前面加一排「收藏」，打开才取，空的不出，不写数量；外接卡片的菜单加「收藏 / 取消收藏」。不和「想看」自动对齐：想看是还没看的，收藏没有时间，对齐时会误删用户在别处存的。不过主页的「查看您的收藏」指的就是想看（HomeView.swift:450），要是想并成一个，只做「加想看时顺手收藏」，不反着删。这一点要问用户。
  [files] ["ios/Cuven/UI/ServerViews.swift", "ios/Cuven/UI/Motion.swift", "ios/Cuven/External/EmbyClient+State.swift", "ios/Shared/L10n/L10n.en.json"]
  [requests] 打开服务器那一页 +1；收藏、取消各 1 个
===== should | 要补的测试
  [today] tests/emby 只测了上报的正文，进度读回来、已看、收藏、补报都没有用例。
  [evidence] 在 tests/emby 里搜 Resume、PlayedItems、Favorite：0 处。UserData 只在一条坏数据里出现（offline.swift:258）；report 在 offline.swift:1562-1596、live.swift:112。
  [fix] offline.swift（纯逻辑）：谁新听谁的、位置大于 0 又是已看、下一集没有时间、没进过列表的不隐藏、清掉的不回来、版本不同按集号对、老数据解得开。live.swift（三个版本）：另一台设备看了拉回来、看完、移除后再看又回来、没片长的 .strm、令牌作废、早的补报不盖新的、两个库各一份、4.7 的集不共用、DatePlayed 的写法。例子可以直接搬：tools/emby-briefs/proto-state-check.swift.txt。
  [files] ["tests/emby/offline.swift", "tests/emby/live.swift"]
  [requests] 只打本机的测试服务器
===== skip | 定时拉、WebSocket、整份已看清单、浏览列表上的已看角标
  [today] 都没有。
  [evidence] 打开、回前台、下拉时各拉一次已经够新。浏览列表带 UserData，60 部剧的耗时变成 3 倍（4.10：4.8→14 毫秒；4.7：4.3→12 毫秒），公益服上每翻一页都要付。整份已看清单可能有几千条，等于扫库。
  [fix] 不做。已看只在详情页显示（第 7 条，不多发请求）。以后真要只取变化，用 MinDateLastSavedForUser：没有变化时 8 毫秒，清掉的也会给出来。
  [requests] 0
===== skip | 外接进度放进 Cuven 云同步、用 /Shows/NextUp
  [today] 都没有。
  [evidence] /Shows/NextUp 三个版本都回空的，要加 LegacyNextUp=true 才有；Resume 已经带着下一集。外接影片的片名、封面地址不往账户服务传，是现在的约定（Stores.swift:155）。
  [fix] 不做。几台设备登录同一台服务器，各自拉就对上了，服务器自己就是中转。
  [requests] 0
  ?: Jellyfin 没有试：它的 Resume 可能不带下一集，也可能没有 HideFromResume、OfflineActions。动手前要单独核，核不到就只对 Emby 开。
  ?: 界面没有在手机上跑：小组件、半折面板、详情页按钮的说法来自读代码；加的一排「收藏」、开关、菜单在折起的 iPhone 上版面对不对，要看真机。
  ?: 最大只试过 1 万条目、30 条在看的库；手机的钟差得多时按响应头 Date 校正，这一步写了，没有真的把钟调错来试。
