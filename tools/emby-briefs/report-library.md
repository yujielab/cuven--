# 调查报告：媒体库、浏览

每条：[today] 现在的样子，[evidence] 怎么量出来的，[fix] 建议怎么改，[files]，[requests] 多几个请求，[risk]。ok 开头的是核过没问题的，?: 是没核到的。
行号是改公共底子以前量的，可能差几十行。

ok: 库：电影、剧集、混合（没选种类的）列得出来、翻得动，四种排序三个版本都对（剧按最近添了集排也对）；用户在 Emby 里排的库的先后（OrderedViews）跟着走，藏起来的库（MyMediaExcludes）不出现。
  ok: 版本：同一文件夹的几个版本、4.10 自己并好的、4.7 / 4.8 分成两个条目的同一部，详情页都并进版本菜单；一集有几个版本取清楚的那份。ISO / BDMV / VIDEO_TS 认作光盘（交给服务器转码、不给下载），.strm 放得出来。
  ok: 剧：特别篇单独一季，夹在正片季里的滤掉；没有季文件夹、4.7 的 Season Unknown 当第 1 季；缺的集、还没播的集不出现。「航海王 - 1001」是服务器自己认成第 10 季第 1 集的，三个版本都这样，App 照它的。
  ok: 没有 TMDB 编号、没有年份、片名就是文件名的片子显示正常、点得开；花絮、预告片、CD2 不会混进片库列表。
===== must | 家庭视频、音乐视频的库整个不见
  [today] 服务器页、「要收哪些库」里都没有这两种库，搜也搜不到里面的片子，也没有任何提示。
  [evidence] 4.7.14 / 4.8.11 / 4.10.3 的 /Views 都给 homevideos、musicvideos，libraries() 只放行 movies / tvshows / 没写种类的（EmbyClient+Browse.swift:34-39）；真跑 App 代码只列出电影、混合、剧集、演唱会。照 App 的 IncludeItemTypes=Movie,Series 问这两个库是 0 条，换成 Video、MusicVideo 三个版本都有，PlaybackInfo 说能直接放、原文件也取得全。单独按编号取、搜索不带这两种也是空的。
  [fix] libraries() 放行这两种；page() 按库的种类问 Video 或 MusicVideo；titles()（158 行）、EmbyItem.own 也认，不然点开是空的、看了一半的会被当成「没了」。newest、places()、ServerFeed.everywhere（ExternalBrowse.swift:329，不是 movies 的都当剧集）要把它们排除。4.8 / 4.10 的画面是 16:9 截图、4.7 没有图：用 DSWideLockup，片名压在画面左下。搜索加 MusicVideo。
  [files] ["ios/Cuven/External/EmbyClient+Browse.swift", "ios/Cuven/External/EmbyClient+Wire.swift", "ios/Cuven/External/ExternalBrowse.swift", "ios/Cuven/UI/ServerViews.swift"]
  [requests] 滚到那一排 1 个（20 部），往下翻每页 1 个，点开 1 个；后台刷新不多问。
  [risk] 点开过的会经 put() 收进清单、混进「电影」：要做个记号，只在服务器页和「继续观看」里出现。
===== must | 翻一个库时没有筛选
  [today] 整库页只能换四种排序，大库里挑不出「没看过的科幻片」。
  [evidence] ServerLibraryView 只有「排序」菜单（ServerViews.swift:178 起）；官方网页版有类型、年份、标签、工作室、分级、编码、已看 / 未看、连载状态，收藏单独一页。照 App 的请求（Recursive、ParentId、StartIndex 翻页）三个版本都对：IsPlayed=false、IsFavorite=true、Genres=科幻|战争（竖线；逗号是 0 条）、Years=2021,1994、Is4K=true、SeriesStatus=Continuing，叠着用也对。Resolutions 不认，ExtendedVideoTypes 4.7 不认。
  [fix] 同一个菜单里，排序下面加「没看过」「收藏」「4K」和「类型」「年份」两个子菜单；剧集库把 4K 换成「连载中」。Scope.library 多一个 filter，page() 拼进参数。类型名原样发给服务器，显示时过 ExternalGenre.chinese。能选的类型、年份问 /Genres、/Years（带 UserId、ParentId、IncludeItemTypes、Recursive，三个版本都试过）。选了的，菜单图标填实；没有结果时给「清除筛选」。排序不用再加。
  [files] ["ios/Cuven/External/EmbyClient+Browse.swift", "ios/Cuven/External/ExternalBrowse.swift", "ios/Cuven/UI/ServerViews.swift", "ios/Shared/L10n/L10n.en.json"]
  [requests] 一个库第一次点开菜单 2 个，记到退出 App；换一次筛选 1 个，往下翻每页 1 个（和现在一样）。
  [risk] Is4K 接口说明里没写，三个版本实际都认；不认的服务器会把整个库原样给回来。
===== must | 没有海报的片子是一张空白灰卡
  [today] 服务器页、整库页里，没刮到海报的片子和剧一个字都没有，和正在加载的占位一个样，认不出是哪部。
  [evidence] 真跑 App 代码：4.10 上 .strm、ISO、蓝光 / DVD 文件夹的片子和 11 部剧，posterArt / seriesPosterArt 给的是 nil；4.7 上没刮过的电影几乎都是。LibraryGridCard（LibraryViews.swift:95）、DSPosterLockup（Design.swift:612）只在有字标时才画字，片名只给旁白；posterArt（Stores.swift:2039）也不退到背景图。
  [fix] 两种卡在 art 是 nil 时把片名写在卡面里（和 DSPosterLogo 的文字兜底同一种字，居中，最多四行）；有背景图的先裁背景图、下面压片名。不在卡下面加字。所有用这两种卡的地方一起好，包括 WebDAV 的。
  [files] ["ios/Cuven/UI/Design.swift", "ios/Cuven/UI/LibraryViews.swift", "ios/Cuven/Core/Stores.swift"]
  [requests] 0
===== must | 服务器上的合集（BoxSet）看不到
  [today] 系列电影、管理员整理的片单，在 App 里哪儿都没有。
  [evidence] 只要有一个合集，三个版本的 /Views 都多出「合集」（boxsets），libraries() 丢掉它。列合集：IncludeItemTypes=BoxSet&Recursive=true，多数带海报。取里面的：ParentId=合集编号，不带 Recursive、IncludeItemTypes、SortBy，成员和先后三个版本都对，StartIndex 翻页也对；照现在 list() 那样带着问，4.8 少一部剧，4.10 把剧换成了一集集。
  [fix] libraries() 放行 boxsets：服务器页照 /Views 的先后给它一排合集海报，标题点进整页。点一个合集走现有的 .serverLibrary，ExternalRoot(type: "set")；page() 遇到 set 不带那三样参数去问，只留电影和剧，收起排序菜单。没海报的合集用「空白灰卡」那条的写法。不并进 App 自己的「合集」：那是本机按系列挑的影片片段（ClipCollections），不是片单。
  [files] ["ios/Cuven/External/EmbyClient+Browse.swift", "ios/Cuven/External/ExternalBrowse.swift", "ios/Cuven/UI/ServerViews.swift"]
  [requests] 滚到那一排 1 个，点开一个合集 1 个（60 部以内）。
  [risk] newest、搜索、「这部有没有」都要把 boxsets 库排除，不然每轮白问。
===== must | 没写集号的集被编成「第 N 集」，日期和集名都丢了
  [today] 按日期出的综艺、脱口秀成了「第 1、2、3 集」；「第10集.mkv」前面缺几集时写成「第 4 集」。
  [evidence] 三个版本一样：每日秀.2024.05.06.mkv 只有 PremiereDate、没有 IndexNumber；「第10集.mkv」也没有，名字就是「第10集」。App 真跑：每日秀 → 第 1/2/3 集，Finale、Pilot → 第 1、2 集。号是 EmbyClient+Browse.swift:245-252 顺着编的，和文件名一样的名字在 263 行被丢掉；AppModel.episodeInfo（ExternalStore.swift:701-722）又拿编的号去配 TMDB 的集名、剧照。
  [fix] 没有 IndexNumber 的先从文件名认「第10集」「E10」；还认不出的留着编的号（排序、进度、下一集用），另给一个 label：有 PremiereDate 写日期（L10n.locale），没有就写文件名。EpisodeFile 带上 label，badge()（WebDetail.swift:627）、播放的副标题、下载名先用它；episodeInfo 里这样的集不配 TMDB，只用服务器自己的简介和图。
  [files] ["ios/Cuven/External/EmbyClient+Browse.swift", "ios/Cuven/External/ExternalModels.swift", "ios/Cuven/External/ExternalStore.swift", "ios/Cuven/UI/WebDetail.swift", "ios/Cuven/Core/Models.swift"]
  [requests] 0
===== should | 用户不想在「最新」里看到的库照样冒出来
  [today] 在 Emby 的主页设置里不让它出现在「最新」等栏目的库，它的片子照样出现在 App 主页那一排和片库里。
  [evidence] App 只读 MyMediaExcludes（EmbyClient+Wire.swift:122-133），newest() 整台一起问，LatestItemsExcludes 里的库照样有。/Users/{uid}/Items/Latest 在 4.7、4.10 上两样设置都认：IncludeItemTypes=Movie 给电影，Episode 按剧并好、Limit 数的是剧（填 Series 不行：4.10 什么都给，4.7 是空的），Fields 也给全。它默认不给看过的（HidePlayedInLatest 三个版本都默认开）。
  [fix] EmbyUser 多解 LatestItemsExcludes。没挑库、又设过这两样里任一样的人，newest() 改问 /Items/Latest 两次（Movie、Episode，Limit=40，Fields 照旧）；都没设过的照现在的问。翻库、搜索不受影响。
  [files] ["ios/Cuven/External/EmbyClient+Wire.swift", "ios/Cuven/External/EmbyClient+Browse.swift", "ios/Cuven/External/EmbyClient+Kept.swift"]
  [requests] 每轮还是 2 个；藏过库的人从每个库 1–2 个降到一共 2 个。
  [risk] 这样取的不含看过的；正在看、想看、下载了的由 pins 留住。
===== should | 分成 CD1 / CD2 的电影只放得出一段
  [today] 只放主条目那一段，放完就停；片名还带着「- cd1」「-part1」。
  [evidence] 三个版本都并成一个条目：Fields=PartCount 给段数（4.7 只在大于 1 时给），/Videos/{id}/AdditionalParts?UserId= 给其余几段，每段都能单独放。App 只放主条目；4.8 上三段的 Ben-Hur 主条目是 part2，真跑就从第二段开始。片名真跑是「Kill Bill (2003) - cd1」「Ben-Hur (1959)-part1」。
  [fix] whole 里加 PartCount；大于 1 的点开时问一次 AdditionalParts，几段按文件名排好存进 ExternalMovie.parts。第一段当 PlayRequest，其余放进 queue（Player.swift:2221 放完接着放），这几段不受「自动播放下一集」开关管。「继续播放」要看几段里哪段有进度。EmbyNaming.title 去掉结尾的 cd1 / part1 / disc 1。
  [files] ["ios/Cuven/External/EmbyClient+Browse.swift", "ios/Cuven/External/EmbyClient+Wire.swift", "ios/Cuven/External/EmbyClient+Names.swift", "ios/Cuven/External/ExternalModels.swift", "ios/Cuven/UI/WebDetail.swift", "ios/Cuven/Core/Player.swift"]
  [requests] 只有分段的片子点开时多 1 个。
  [risk] 下载只会下到一段：要么几段一起下，要么这种片子先不给下载。
===== should | 一个文件两集的，后一集像是缺了
  [today] S01E02-E03 只写「第 2 集」，下一集直接是第 4 集。
  [evidence] 三个版本都给 IndexNumber=2、IndexNumberEnd=3；真跑 App，《人生切割术》第 1 季列出 1、2、4。EmbyItem 没解 IndexNumberEnd，EmbyClient+Browse.swift:249 写着「一个文件里有两集的按头一集算」。
  [fix] 解 IndexNumberEnd，ExternalEpisode、EpisodeFile 带上 last；badge() 写「第 2–3 集」，播放按钮、「下一集」、下载名都经过它。集名、剧照用头一集的，时长用服务器给的整个文件的。
  [files] ["ios/Cuven/External/EmbyClient+Wire.swift", "ios/Cuven/External/EmbyClient+Browse.swift", "ios/Cuven/External/ExternalModels.swift", "ios/Cuven/External/ExternalStore.swift", "ios/Cuven/Core/Models.swift", "ios/Cuven/UI/WebDetail.swift", "ios/Shared/L10n/L10n.en.json"]
  [requests] 0
===== should | 演员页不知道他在服务器上还有哪些片子
  [today] 没有 TMDB 编号的片子，点演员只有照片和名字；有编号的，作品也只列手上那一小批。
  [evidence] People[].Id 在 people()（EmbyClient+Browse.swift:415）就丢了，person() 没编号直接是 nil（Stores.swift:2142），works() 只翻手上的片库。三个版本都问得到：取这个人的条目给出 ProviderIds.tmdb；IncludeItemTypes=Person&AnyProviderIdEquals=tmdb.编号 找得到这个人（4.7 的 /Persons 不认这个筛选，要用 /Users/{uid}/Items）；PersonIds=编号&IncludeItemTypes=Movie,Series 给出他在这台上的片子。
  [fix] ExternalPerson、CastMember 留下服务器和这个人的编号。打开演员页时：没有 TMDB 编号的取他的条目，拿到编号就照平常的演员页走；有编号的按编号找到人。再用 PersonIds 取作品，host() 换成卡接进「作品」那一段，和片库里的按 TMDB 编号去重。
  [files] ["ios/Cuven/External/EmbyClient+Browse.swift", "ios/Cuven/External/ExternalModels.swift", "ios/Cuven/External/ExternalShelf.swift", "ios/Cuven/External/ExternalBrowse.swift", "ios/Cuven/Core/Models.swift", "ios/Cuven/Core/Stores.swift", "ios/Cuven/UI/ActorPage.swift"]
  [requests] 打开演员页时每台服务器 2 个，10 分钟内不重问。
  [risk] 按人找作品在很大的库上可能慢：8 秒没回来就算了，不耽误页面。
===== should | 服务器自己的预告片、花絮看不到
  [today] 没有 TMDB 编号、或 Apple TV 上没有的片子没有预告片；花絮哪儿都没有。
  [evidence] 没编号的外接片子 atv() 直接返回 nil（Stores.swift:1665、1892）。Fields 加 LocalTrailerCount、SpecialFeatureCount 就知道有没有（后者要点名才给）；/Users/{uid}/Items/{id}/LocalTrailers（电影、剧）和 /SpecialFeatures 三个版本普通用户都能取，花絮带种类（删减片段、采访、幕后…）和名字，4.8 / 4.10 还有画面，都放得了。剧的花絮是空的。
  [fix] whole 里加这两个计数，大于 0 才问。Apple TV 有预告片时照旧用它的，没有才用服务器的；花絮接在同一排后面，卡上写它自己的名字。TrailerDeck 只会放直接给地址的 HLS：Trailer 加 path，带 path 的交给 PlayerCoordinator（ExternalStore.open 拿编号就能放），不记进度、不进「继续观看」、不向服务器报看过。
  [files] ["ios/Cuven/External/EmbyClient+Browse.swift", "ios/Cuven/External/EmbyClient+Wire.swift", "ios/Cuven/Core/Models.swift", "ios/Cuven/Core/Stores.swift", "ios/Cuven/Core/Player.swift", "ios/Cuven/UI/WebDetail.swift"]
  [requests] 有预告片的片子点开多 1 个，有花絮的再多 1 个；没有的 0。
===== should | 没有 TMDB 编号的片子没有剧照
  [today] 详情页少「剧照」那一段，服务器上其实有好几张背景图。
  [evidence] 剧照只来自 TMDB：ExternalShelf.meta 不填 stills；请求写死 ImageTypeLimit=1（EmbyClient+Browse.swift:303）。给一部片放 4 张 fanart，三个版本都是：ImageTypeLimit=1 回 1 张，=10 回 4 张，Images/Backdrop/3 取得到。
  [fix] 取全资料时把 ImageTypeLimit 提到 10，第 0 张照旧给头部，其余的拼成 Meta.stills；TMDB 有剧照的仍用 TMDB 的。
  [files] ["ios/Cuven/External/EmbyClient+Browse.swift", "ios/Cuven/External/EmbyClient+Wire.swift", "ios/Cuven/External/ExternalModels.swift", "ios/Cuven/External/ExternalShelf.swift"]
  [requests] 0（图片本身另算，翻到才取）
===== should | 「更多××电影」只从手上那一小批里挑
  [today] 服务器上的片子，详情页底下推荐的几乎不会是同一台服务器上的。
  [evidence] related(to:)（Stores.swift:2583）只翻片库，而清单里每台只有最新 40 部和用过的。/Items/{id}/Similar?UserId=&Limit=12&IncludeItemTypes=Movie 三个版本都给同类的；片子没有类型时 4.7 / 4.8 会乱给剧，4.10 是空的。
  [fix] 外接的片子、有类型、片库里凑不满 3 部时，滚到那一段问一次 Similar（剧用 Series），host() 换成卡，标题照旧。没问成就不出现。
  [files] ["ios/Cuven/External/EmbyClient+Browse.swift", "ios/Cuven/External/ExternalBrowse.swift", "ios/Cuven/UI/WebDetail.swift"]
  [requests] 滚到那一段 1 个，10 分钟内不重问。
===== should | 4.7 / 4.8 的库里同一部片出两张一样的卡
  [today] 1080p、4K 分在两个文件夹的片子，在「最新加入」和整库页里并排两张。
  [evidence] 4.10 自己并成一个条目，4.7 / 4.8 是两个。真跑 App：详情页里并成了两个版本，整库页里《Inception》还是两张——ServerFeed 按条目路径去重（ExternalBrowse.swift:306，HomeEntry.id 就是路径）。
  [fix] ServerFeed 去重时再认「种类 + TMDB 编号」：同一部后来的不再出卡，它那一份点开详情页时 look(for:) 本来就会并进版本菜单。
  [files] ["ios/Cuven/External/ExternalBrowse.swift"]
  [requests] 0
===== should | 3D 版本分不出来
  [today] 一部片有 2D、3D 两份时，版本菜单里都只写「1080p · 大小」。
  [evidence] 服务器在那一份上给 Video3DFormat=HalfSideBySide（Gravity 的「3D.HSBS」），App 没解；MediaSpec（DetailAbout.swift:237）和 DetailVersionMenu.labels 都不认 3D，比规格的 rank 也不看它。文件名不规范的（Avatar (2009).3D.HSBS.mkv）服务器在版本上不写，只能看文件名。
  [fix] MediaSpec 从文件名认 3D / HSBS / SBS / HOU，EmbyNaming.file 在有 Video3DFormat 时补进名字；版本名写「1080p · 3D」，rank 把 3D 排在同一部的 2D 后面。
  [files] ["ios/Cuven/UI/DetailAbout.swift", "ios/Cuven/UI/DetailVersions.swift", "ios/Cuven/External/EmbyClient+Wire.swift", "ios/Cuven/External/EmbyClient+Names.swift"]
  [requests] 0
===== skip | 播放列表
  [today] App 里看不到。
  [evidence] 三个版本普通用户都能建、能列（IncludeItemTypes=Playlist），/Playlists/{id}/Items 取得到；可是把剧加进去会拆成一集一集，App 只有电影和剧两种卡（HomeEntry，Models.swift:855）。
  [fix] 先不做：要先有「单独一集」的卡和队列，合集已经盖住大半用处。
  [requests] 0
===== skip | 字母跳转，按标签、工作室、分级筛选
  [today] 没有。
  [evidence] /Items/Prefixes 对中文片名一部给一个字（盗、某、沙…），A–Z 条用不上；NameStartsWith 认的是 SortName（The Matrix 在 M 下），中英文的先后 4.7 和新版本还相反。Tags、StudioIds、OfficialRatings 三个版本都能用。
  [fix] 不做：中文库里字母条没用，找一部片用搜索更快；标签、工作室的名字又多又杂，菜单里放不下。真要加，和「翻一个库时没有筛选」那条走同一个 filter。
  [requests] 0
===== skip | 直播电视、音乐、照片、文件夹视图
  [today] 这几种库不出现。
  [evidence] 直播：服务器日志写着要有效的 Emby Premiere 才给，拿不到频道；库的种类是 livetv。文件夹视图：三个版本的 /Views 里都没有这一种，是客户端自己不带 Recursive 一层层翻 ParentId。音乐、照片的库照 App 的请求是 0 条。
  [fix] 不做：App 自己有直播页；音乐、照片不是这个 App 放的东西；文件夹视图只对没整理的库有用，已有整库页和搜索。
  [requests] 0
===== skip | YouTube 预告片、缺的集和还没播的集
  [today] 不显示。
  [evidence] RemoteTrailers 给的是 YouTube 网址，App 的播放器只放得了视频地址。缺集：库里插了没有文件的集，服务器照样列出来（MediaSource 的 Type 是 Placeholder），App 滤掉了，只列能放的。
  [fix] 不做：网页视频要另外嵌一个播放器；列出放不了的集没有用。
  [requests] 0
  ?: 大服务器上 /Genres、/Years、Similar、PersonIds、列合集要多久、会不会撞上限流：手上的库只有几十个条目。
  ?: 只看了代码、没有真机画面的：空白灰卡的样子、编出来的集号配上别的集的 TMDB 名字和剧照（测试里连不上片库后台）、版本菜单里的 3D。
  ?: 没条件试的：Emby 直播频道（要 Premiere）；由刮削器真的导入的缺集（只往数据库里插了空壳）；4.8 上 Items/Latest 认不认 LatestItemsExcludes（只试了 4.7、4.10）。
