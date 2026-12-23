# 调查报告：人多的服务器、反向代理、多条线路

每条：[today] 现在的样子，[evidence] 怎么量出来的，[fix] 建议怎么改，[files]，[requests] 多几个请求，[risk]。ok 开头的是核过没问题的，?: 是没核到的。
行号是改公共底子以前量的，可能差几十行。

ok: 七种跳转写法都能放、能拖：不跳、302（emby2Alist）、307（go-emby2openlist，参数认大小写）、直链写在 DirectStreamUrl 里、只跳转不给 DirectStreamUrl、MP4、strm。每次都先问 PlaybackInfo；有几个版本的，放的就是选的那个。
  ok: 302 跳出来的直链过期、用一次就废、只认要它时的 User-Agent、传到一半断掉、不给 HEAD：都接得上，过期只多问 1 次。
  ok: 直链只许 1 条或 2 条连接（多了回 403 / 503）：连着拖 5 次都放得出来。取流接口限成 5 秒 5 次：拖动最慢约 6 秒，不断。
  ok: 放着放着服务器 502 三秒：接得上（最慢一段约 6 秒）。502 八秒：坏一段，服务器好了后面照放。
  ok: 取清单遇到 429 会照 Retry-After 等（最多 30 秒）再试一次；出什么错，旧清单都留着。gzip 认得。
  ok: 请求省：加服务器 5 个，更新 3 个，翻一页 1 个，搜一次每台 1 个，点开剧 3 个，点开电影 1 个，放 2 个。照平常用一遍（16 个动作）共 31 个，不含图片。不扫库，不用 Latest、Similar、人物这些常被关掉的接口。
  ok: 跳到别的主机时令牌都去掉（ExternalHTTP 的 willPerformHTTPRedirection）。
  ok: 同一台服务器换个地址再加：编号不变，看到哪儿、片单、下载都还在。
  ok: 外接影片不会自动预先缓存（Precache.swift:428），点了下载才下。
  ok: Emby 4.9 起清单对普通用户只给默认版本，App 已经要了 AlternateMediaSources（https://emby.media/community/topic/148258-getshowsbyidepisodes-returns-incomplete-mediasources-for-non-admin-users-since-49x/）。
===== must | 账户不许下载，App 照样能下
  [today] App 不看账户有没有下载权限：没权限也给下载，走播放地址把整部下完。
  [evidence] 自己起的 4.10.3：关掉账户的 EnableContentDownloading，App 仍经 /videos/17/original.mkv 下完 148/148 MB；同一账户问 /Items/17/Download，回 403「does not have access to DownloadContent feature」。仓库里搜不到 Policy。论坛里说 Emby 服普遍不让离线缓存，查到就封号：https://v2ex.com/t/1096382（19 楼）、https://www.v2ex.com/t/1140300（31 楼）。go-emby2openlist 的示例配置就是 download-strategy: 403。
  [fix] 登录回应和 /Users/{id} 里多读 Policy.EnableContentDownloading，记在 ExternalServer 上（可空，旧数据照样解得开）。是 false 时 ExternalStore.hasOriginal 回 false，下载钮就不出现（Precache.swift:400 已经看它）。下载改走 /Items/{item}/Download?mediaSourceId=，由服务器和反代决定给不给；三个版本上它都认 Range、分得清版本、ETag 和 /stream 一样，strm 在 4.10 上给的也是真影片。回 403 就停，说「此服务器不允许下载。」，不改走播放地址。
  [files] ["ios/Cuven/External/EmbyClient.swift", "ios/Cuven/External/EmbyClient+Wire.swift", "ios/Cuven/External/EmbyClient+Browse.swift", "ios/Cuven/External/EmbyClient+Stream.swift", "ios/Cuven/External/ExternalModels.swift", "ios/Cuven/External/ExternalStore.swift", "ios/Cuven/External/ExternalSource.swift", "ios/Cuven/Core/Precache.swift"]
  [requests] 登录、没选媒体库的更新：0，回应里本来就有。选了媒体库的，每次更新多 1 个 /Users/{id}。下载本身不多发。
  [risk] 反代把下载接口全关掉的，原来下得了的以后下不了：这是服务器的意思。
===== must | 直链回一次 403，就说「此账户没有访问权限」并关掉播放器
  [today] 读文件那层不分是谁回的：网盘那头的 401 / 403 / 404 / 410 当成账户没权限、片子没了，播放器直接关。第一次打开也不重试。
  [evidence] 假反代 302 之后直链回一次 403：App 当场报 forbidden（ExternalReader.swift:126 → ExternalText.swift:47 → Player.swift:656 关掉）。取流头一次 429 / 500 / 502 / 503 也当场失败。下载那边已经分清了（ExternalSource.swift:87–91）。网盘直链常这样：115 超过 2 条线程就卡（emby2Alist 的 CHANGELOG 604–605 行）、换了 User-Agent 就拒（https://community.firecore.com/t/playback-error-with-jellyfin-openlist-115-strm-files-possibly-related-to-user-agent-handling/60677）。
  [fix] ExternalFileReader.attempt 照下载那边的规矩：停在别人主机上的这几种，当断了一下，再要一次；连着被拒超过 3 回就换成 .server(code)，不再一遍遍问。自己服务器说的照旧。open() 的第一次请求加两次重试（1 秒、2.5 秒）。在拷贝里试过：直链头一次 403、取流头一次 429 / 500 / 502 / 503，都在 1 秒左右打开；一直 403 的 3.5 秒后交给播放器自动恢复。试做的改动：tools/emby-briefs/proto-reader.diff
  [files] ["ios/Cuven/External/ExternalReader.swift"]
  [requests] 平时 0。直链被拒一次，多 1 次 /stream。
  [risk] 反代一直给同一个死直链时，多问几次才停，有上限。
===== must | 一台服务器只能有一个地址，没有多条线路
  [today] ExternalServer 只有一个 base：它不通，整台就用不了。用另一个地址再加，会把原来的换掉；改地址要重输密码。
  [evidence] 实测再加会换掉（ExternalStore.swift:185–198）。Infuse 8.4.6 一台填几个地址，按先后连到通为止：https://community.firecore.com/t/infuse-8-4-6-now-available/60018 ；SenPlayer 能自动更新线路、播放页切换：https://apps.apple.com/cn/app/id6443975850 ；EMTV 手动切换：https://apps.apple.com/us/app/id1671608662 。有现成的线路接口 GET /emby/System/Ext/ServerDomains：https://github.com/uhdnow/emby_ext_domains 。在拷贝里试做：A 全 502，更新时自动换到 B；编号对不上的跳过。
  [fix] ExternalServer 加可空的 lines（地址、名字、信任的证书），base 仍是正在用的那条，编号不变，进度、片单、下载都认。ExternalStore.media() 只在连不上、502–504、52x 时按先后问别的线路的 /System/Info/Public，编号对得上才换，一分钟最多一轮；401 / 403 / 404 / 429 不换。界面在「登录信息」下面加一行「线路」：选、加、删，进去时各测一次快慢，服务器给了线路表就列出来让人选。换线时清掉 links、seasons、Precache.bases，图片地址换前缀。正在放的不动，断了由播放器的恢复在新线路上接着放。试做的改动：tools/emby-briefs/proto-lines.diff
  [files] ["ios/Cuven/External/ExternalModels.swift", "ios/Cuven/External/ExternalStore.swift", "ios/Cuven/UI/ExternalServersView.swift", "ios/Cuven/Core/Precache.swift", "ios/Shared/L10n/L10n.en.json"]
  [requests] 平时 0。不通时每条线路 1 个。打开「线路」那页每条 1 个，加 1 个线路表。
  [risk] 海报按整个地址记缓存，换线后要重取。trusts() 和 ExternalImageTrust 要认每条线路。WebDAV 的编号从地址算，先不给它做。
===== should | 清单回一次 403，就当成要重新登录
  [today] 防火墙、人机验证、用 403 限流的服务器：那一行变成「需要重新登录」，不再自动更新，搜索也悄悄跳过这台，直到手动更新或重开 App。
  [evidence] 假反代让清单头两次 403、之后正常：状态停在「需要重新登录」，自动更新没再发请求，搜索没问这台（ExternalText.swift:39–44、ExternalStore.swift:313、ExternalBrowse.swift:20）。令牌其实一直有效。没有公开数据说这有多常见。
  [fix] 只有登录那一步的 403 才算要重新登录：ExternalStore.login() 里换成单独一种错，needsSignIn 只认它。取清单的 403 显示「无法更新」，留在 reachable 里，照旧 15 分钟自动更新一次；连着 403 就把间隔翻倍。
  [files] ["ios/Cuven/External/ExternalText.swift", "ios/Cuven/External/ExternalStore.swift", "ios/Cuven/External/ExternalBrowse.swift"]
  [requests] 0，照原来的间隔。
===== should | 直链写在 DirectStreamUrl 里的，过期后不再要新的
  [today] 有的服务器把网盘直链直接写进 PlaybackInfo 的回应。过期后每一段都 403，要等播放器第二次自动恢复、从头重开才好。
  [evidence] 假反代：过期后每段都是 403，App 没再发 PlaybackInfo；回 401、410 的也一样。这种写法见 https://www.nodeseek.com/post-974859-1 、https://www.nodeseek.com/post-767126-9（只看到搜索摘要）。
  [fix] ExternalStream 多带一个 renew：地址在别人主机上时，再问一次要原文件的 PlaybackInfo，用新的 DirectStreamUrl。ExternalFileReader 被直链拒了就用它，一分钟最多一次。在拷贝里试过：过期后多 1 个 PlaybackInfo，段不断，最慢 0.3 秒。改动在上面那份 reader.diff 里。
  [files] ["ios/Cuven/External/ExternalModels.swift", "ios/Cuven/External/ExternalReader.swift", "ios/Cuven/External/ExternalFilm.swift", "ios/Cuven/External/EmbyClient+Stream.swift"]
  [requests] 每过期一次 1 个。
===== should | PlaybackInfo 一次 429 或 502 就打不开，也不看 Retry-After
  [today] 当场失败，由播放器隔 0.5 / 2 / 5 / 10 秒整个重来，每次又是 2 个 PlaybackInfo。限流时越试越糟。
  [evidence] 假反代让 PlaybackInfo 头一次回 429（Retry-After: 2）或 502：7 毫秒就报错。EmbyClient+Stream.swift:62 没写 turns，所以 reply() 不重试；它本来会照 Retry-After 等。emby2Alist 的 FAQ（547–568 行）教人限成每个 IP 每秒 1 次、同时 5 条连接，超了回 503：https://github.com/chen3861229/embyExternalUrl
  [fix] playback() 加 turns: 2，等待最多 10 秒，更久的照现在交给播放器。500 不重试：Emby 用它表示片子没了，后面还要核对。在拷贝里试过：429 等 2 秒、502 等 1 秒后打开。
  [files] ["ios/Cuven/External/EmbyClient+Stream.swift", "ios/Cuven/External/EmbyClient.swift"]
  [requests] 平时 0。出错时多 1–2 个，比整个重来少。
===== should | PlaybackInfo 本来许等 60 秒，实际 25 秒就断
  [today] 代码写着 timeout: 60，ExternalHTTP 把 60 当成「没写」，换成 25 秒。第一次放的 strm，服务器要先去探文件，慢的就打不开。取一季的集也是这样。
  [evidence] 假反代让 PlaybackInfo 慢 20 秒：能放；慢 30 秒：25.0 秒时报 unreachable。ExternalHTTP.swift:120；写了 60 的两处是 EmbyClient+Stream.swift:62、EmbyClient+Browse.swift:242。有人专门写工具提前触发 strm 的 PlaybackInfo，就为省这段等待：https://www.nodeseek.com/post-881831-1（搜索摘要）。
  [fix] 两处改写成 61，或者让 ExternalHTTP 换个办法认「没写」。
  [files] ["ios/Cuven/External/ExternalHTTP.swift", "ios/Cuven/External/EmbyClient+Stream.swift", "ios/Cuven/External/EmbyClient+Browse.swift"]
  [requests] 0
===== should | 服务器说了不转码，App 还去请它转码
  [today] emby2Alist 默认把 SupportsTranscoding 改成 false，却留着 TranscodingUrl。App 只看地址在不在，于是没有索引的 MKV、没有能出声音轨的、引擎解不快的都去请服务器转，转不成就放不了。
  [evidence] emby.js 410–418，modules/emby-live.js（不许转码时把 /master 跳到直链）：https://github.com/chen3861229/embyExternalUrl 。EmbyClient+Wire.swift:222 没看 SupportsTranscoding；用到它的是 ExternalFilm.swift:28、47、67。假反代上放一部没有索引的 MKV：/master 被跳到直链，本机回 503。三个真版本上，要原文件的回应都是 false、没有地址，要转码的是 true、有地址，照它判断没问题。
  [fix] EmbyClient+Wire.swift:222：SupportsTranscoding 是 true 才取 TranscodingUrl。在拷贝里试过：emby2Alist 那种得到「不能转」，没有反代的照旧能转。之后没有索引的 MKV 会走本机引擎那条路。
  [files] ["ios/Cuven/External/EmbyClient+Wire.swift"]
  [requests] 0。这种服务器上还少几个白问的。
  [risk] Jellyfin 没核对，改之前看一眼它给不给这一项。
===== should | 每次打开都发两个 PlaybackInfo，第二个多半用不上
  [today] 要原文件的、要转码的各问一次，下载也问两次。strm 是一前一后问，时间翻倍。
  [evidence] 每次打开都记到 2 个 PlaybackInfo。它慢 8 秒时，普通片 8 秒打开，strm 要 16 秒。照平常用一遍的 31 个请求里它占 8 个，一半没用上。EmbyClient+Stream.swift:24–35。
  [fix] 要转码的那次留到本机放不了时再问：ExternalStream 不再带现成的转码地址，带一个去问的办法，ExternalPlayback.make 走到转码才用。canConvert（ExternalPlayback.swift:98，Player.swift:1340、1508 在用）改成「服务器没说不行就先当能」。下载那条路不问。
  [files] ["ios/Cuven/External/EmbyClient+Stream.swift", "ios/Cuven/External/ExternalModels.swift", "ios/Cuven/External/ExternalPlayback.swift", "ios/Cuven/External/ExternalFilm.swift", "ios/Cuven/Core/Player.swift"]
  [requests] 每次打开、每次下载问地址各少 1 个；strm 起播等待减半。
  [risk] 要转码的片子多等一个来回；先当能、其实不能的，会多失败一次再报错。没有试做。
===== should | 下载同时 3 截，碰到限连接的直链会反复重问
  [today] 一部同时下 3 截，几部一起时每台主机最多 6 条。直链只许 1–2 条时，多的回 403，App 以为地址过期，又从头问。
  [evidence] 148 MB 一集分 5 截。许 2 条：403 两次，PlaybackInfo 6 个，/stream 3 次。许 1 条：403 七次，PlaybackInfo 10 个，/stream 5 次。最后都下完了。Precache.swift:322–323、885、1220。115 直链超过 2 条线程会卡：emby2Alist 的 CHANGELOG 604–605 行（https://github.com/chen3861229/embyExternalUrl）。
  [fix] 外接影片一次下 1 部、最多 2 截（pump 里对 isExternal 另算）。还有别的截在下时来了 403，先减到 1 截再试，不标地址作废（lapsed 里加这一条）。
  [files] ["ios/Cuven/Core/Precache.swift"]
  [requests] 减少。许 1 条的直链上现在一集 15 个，改后应该只剩开头那 3 个（没试做）。
  [risk] 没限制的服务器上，下载会慢一点。
===== should | 被客户端名单、人机验证拦下，说的是「没有找到服务器」
  [today] 加服务器时不管怎么被拦，都是「在此地址没有找到服务器。请检查地址和类型。」，人会一直去改地址。
  [evidence] 假反代的五种拦法（全 403、全 401、直接断开、200 回一页网页、403 验证页）都是这一句。EmbyClient.swift:46–68：只有服务器出错那一类会换掉 notServer。emby2Alist 能按客户端、设备、User-Agent 回 403「blocked」（config/constant-pro.js）。验证页带 cf-mitigated: challenge：https://developers.cloudflare.com/cloudflare-challenges/challenge-types/challenge-pages/detect-response
  [fix] identify 记下 401 / 403，最后抛一种新错，说「此服务器拒绝了连接。请联系服务器管理员。」；带 cf-mitigated: challenge 的说「此服务器开启了人机验证，暂时无法连接。」。客户端的名字照实报，不改成别家的。
  [files] ["ios/Cuven/External/EmbyClient.swift", "ios/Cuven/External/ExternalModels.swift", "ios/Cuven/External/ExternalText.swift", "ios/Shared/L10n/L10n.en.json"]
  [requests] 0
===== should | PlaybackInfo 的网址里没写是谁、是什么客户端
  [today] 这些只放在请求头和正文里。反代的规则多半看网址，认不出我们；emby2Alist 在网址里找不到令牌，就把服务器自己的 api_key 写进给我们的播放地址。
  [evidence] common/url-util.js 30–62（addDefaultApiKey）、config/constant-pro.js 44–85（规则读网址里的 UserId、X-Emby-Client、X-Emby-Device-Id）：https://github.com/chen3861229/embyExternalUrl 。EmbyClient+Stream.swift:62 没带查询串。三个真版本：网址带上这几项，回应一样，地址里的令牌是自己的。
  [fix] PlaybackInfo 的网址加 UserId、X-Emby-Client、X-Emby-Device-Name、X-Emby-Device-Id、X-Emby-Client-Version、X-Emby-Token，都填自己的真值；Jellyfin 不加。original() 里的 mediaSourceId 写成 MediaSourceId（go-emby2openlist 取流时认大小写）。播放地址要交给 Cuven 后台时，先去掉里面的 api_key，另给用户自己的令牌。
  [files] ["ios/Cuven/External/EmbyClient+Stream.swift", "ios/Cuven/External/EmbyClient.swift"]
  [requests] 0
  [risk] 令牌会进反代的访问日志（只在用户自己的服务器上）。
===== should | /Users/{id} 一次 502，整轮更新就失败
  [today] 没选媒体库的，每次更新先问它有没有藏起来的库；这一个断一下，清单就不取了。
  [evidence] 假反代让它头一次回 502：显示「无法更新」，清单没有问。EmbyClient+Browse.swift:46–62：只放过 404、403 和认不出的回应，也不重试。
  [fix] 加 turns: 2。还不行就用上次的结果接着取清单（有没有藏库记在 ExternalServer 上）。
  [files] ["ios/Cuven/External/EmbyClient+Browse.swift", "ios/Cuven/External/ExternalModels.swift", "ios/Cuven/External/ExternalStore.swift"]
  [requests] 平时 0，出错时多 1 个。
===== should | 一次只给一小截的直链，每截白等 0.3 秒
  [today] 直链把说好的那一截给完了，App 当成断线，等 300 毫秒再要下一截。每截很小、码率又高时会跟不上。
  [evidence] 假反代一次最多给 1 MB：20 秒的片子 13 次请求，取了 3.7 秒；在拷贝里改过后同样 13 次，0.09 秒。ExternalReader.swift:198–213。哪家网盘真这么限，没找到公开例子。
  [fix] 记下 Content-Range 的末尾，正好给到那儿就马上接着要，不算失败。改动在上面那份 reader.diff 里。
  [files] ["ios/Cuven/External/ExternalReader.swift"]
  [requests] 0
===== should | 清单里没有 MediaSources 时，整季的集都不见了
  [today] 剧点开有季，但一集都没有。电影停在简略信息，还能放。
  [evidence] 假反代把 MediaSources 去掉或清空：有季、0 集。EmbyClient+Browse.swift:243 把没有 MediaSources 的集滤掉了。没找到哪家反代真这么做的公开例子。
  [fix] 照电影简略那一支的做法（EmbyClient+Browse.swift 的 movie()）留下这一集，文件只写条目编号，大小、版本空着；放的时候 PlaybackInfo 会给。
  [files] ["ios/Cuven/External/EmbyClient+Browse.swift"]
  [requests] 0
===== should | 海报取不到时不记住，来回滑会反复要
  [today] 图片回 404、429 时什么也不记，卡片每出现一次就再问一次。图片用的 User-Agent 也和别的请求不一样。
  [evidence] 只看了代码：ImagePipeline.swift:209–220 不是 2xx 就回 nil，101–121 取不到不留记录；69 行起的会话没设 User-Agent，别的请求是 CuvenMax/版本（ExternalHTTP.swift）。
  [fix] 外接服务器的图片：404 记 10 分钟不再问，429 照 Retry-After 等；User-Agent 换成 ExternalHTTP.userAgent。只记在内存里。
  [files] ["ios/Cuven/Core/ImagePipeline.swift"]
  [requests] 减少。
===== skip | 冒充别的客户端过名单
  [today] App 照实报自己的名字，被名单拦下就进不去。
  [evidence] https://www.nodeseek.com/post-815204-3（搜索摘要）说不少服禁用 Infuse 的媒体库功能，很多也禁 VidHub。
  [fix] 不做：这是绕过服务器的限制。把话说清楚就够了，见「被客户端名单、人机验证拦下」那条。
  [requests] 0
===== skip | 自动测速，总用最快的线路
  [today] 没有。
  [evidence] 查到的客户端是按先后连到通为止（Infuse）或手动切换（SenPlayer、EMTV），没见到按速度自动挑的。
  [fix] 不做：要定时发请求，来回换还会让海报重取。不通时自动换，快慢在「线路」页给人看、由人选。
  [requests] 做的话每条线路定时 1 个。
===== skip | 直链那头把多余的连接吊着不回
  [today] 只许 1 条、多的不回话时，打开或拖动最多要等 25 秒，之后能放。
  [evidence] 假反代吊住 30 秒：有时要等 25 秒（ExternalHTTP.swift:120 的等待时间）。改短会让慢的网盘打不开。
  [fix] 不做：少见，而且等一等还是放得出来。
  [requests] 0
===== skip | 反代把过期的直链记着 10 分钟
  [today] go-emby2openlist 把跳转结果记 10 分钟；直链在这之前失效，再问给的还是旧的。
  [evidence] 假反代照它的样子跑：10 分钟里每段都 403。https://github.com/AmbitiousJun/go-emby2openlist
  [fix] App 这边治不了，网盘直链一般也不止 10 分钟。按第二条改后，重问有上限。
  [requests] 0
===== skip | 季、集、库、搜索的接口被关掉时另找路
  [today] Seasons、Episodes 回 403 / 404 时说没有权限、找不到；搜索 403 时说这台连不上，本机的结果照样出。
  [evidence] 假反代逐个关过，都有话说，不会卡住。公开的反代只筛搜索、Latest、Similar 的结果，没找到关掉季、集的。
  [fix] 不做：没有真的例子，绕路要多发请求。
  [requests] 做的话每部剧多 1–2 个。
  ?: 要人动手的一件事（不是没核实的）：做测试片时我误把一个文件夹建在了根目录 /没有索引 (2020)/，里面是我自己生成的 9 MB 视频。删除被安全检查拦下，我没有绕过，请手动删。我起的容器和假反代都已停掉，仓库没动。
  ?: AVPlayer 碰到 403 / 503 的分段会停多久：Linux 上没有它，只看了分段的回应和播放器的代码。
  ?: 真的公益服务器里各种做法有多常见：没有访问任何一台，只看了公开源码、更新说明和帖子。
  ?: NodeSeek 的几条只看到搜索摘要，网站不让抓。MediaWarp 的源码现在取不到，客户端名单回什么不清楚；SmartStrm 的 302 是闭源的收费功能。
  ?: VidHub、Yamby 只从搜索摘要知道支持 strm；Forward、Hills、Fileball 没找到公开写明的 Emby 兼容说明。
  ?: 同时播放数、不许播放这两项权限：在自己的 4.10.3 上设了，从本机访问时没拦；从外网访问会不会拦没验。
  ?: 没有索引的 MKV 改走本机引擎后放不放得出来：Linux 上没有引擎，只看了代码（ExternalFilm.swift:47）。
  ?: 多条线路只试了更新、点开、放；下载、海报换线和播放中途断线后换线没有试。
  ?: strm 走下载接口：4.10.3 上给的是真影片；4.8.11、4.7.14 上看到它也去连 strm 指的地址，但那个地址当时没开，没拿到内容。
  ?: iOS 后台下载实际同时开几条连接；/System/Ext/ServerDomains 有多少服务器装了；按 User-Agent 放行的服务器会不会拦海报。
