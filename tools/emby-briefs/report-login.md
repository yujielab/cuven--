# 调查报告：登录、权限、版本

每条：[today] 现在的样子，[evidence] 怎么量出来的，[fix] 建议怎么改，[files]，[requests] 多几个请求，[risk]。ok 开头的是核过没问题的，?: 是没核到的。
行号是改公共底子以前量的，可能差几十行。

ok: 登录：空口令、隐藏的用户，用户名带空格、中文、重音、@、引号、大小写不同，在 4.7.14 / 4.8.11 / 4.10.3 上都登得上（只有 4.7 上首尾带空格的登不上，App 会去掉空格，极少见，不补）。
  ok: 令牌失效：管理员把设备登出后，App 用存着的密码自动登录一次，原来的动作照样成功，一共 3 个请求；移除服务器时令牌真的作废了。
  ok: 版本：用 App 自己的代码把登录、库、翻页、搜索、按编号找、季、集、取流、读文件、报进度、图跑了一遍，3.5.3、4.2.1、4.4.3、4.6.7、4.7.14、4.8.11、4.9.5、4.10.3 都能用；4.9.5 和 4.10.3 回得完全一样。4.11.0.27 测试版除取流（见 PlanLimitExceeded）外也一样。
  ok: 不许转码（视频、音频、换封装三项全关）：原文件照给，App 正常放；本机放不了的格式说「此设备不支持这部影片的格式。」
  ok: 家长分级、只给几个库：列表和库由服务器滤掉，App 照着显示。4.7 有两处漏（按条目编号取、一个库都不给时列出全部），是服务器自己的毛病，不用补。
  ok: 反向代理：子路径、开或不开 /emby 前缀、同主机强制 https（301 / 302 / 307 / 308）、HTTP/2、不给 HEAD、从浏览器整条贴来的地址，都能认、能登录、能放。
  ok: 影片 302 到别的主机（网盘直链）：令牌和 X-Emby-* 都去掉了，Range 留着；登录的 POST 不会跟到别的主机。
  ok: 服务器回 429、503：说法对，也不会黏住，下次照常刷新。
  ok: 中文设备名在 4.7 起的后台里显示正常。
===== must | 口令改了以后，App 反复拿旧密码登录，会把账户锁住
  [today] 口令在服务器上改过之后，每放一部片、每打开一次服务器页面、每点一次「重试」，App 都先吃一个 401，再用存着的旧密码登录一次。连着十来次，账户就被锁几分钟，别的设备用对的口令也登不上。
  [evidence] 用 App 自己的代码跑：改口令后每个动作 = 1 个 401 + 1 次 AuthenticateByName。4.10.3、4.8.11 上累计 10 次失败后回 403（账户被暂时锁定），别的设备登录也 403（8 分钟后再试已解锁）；4.7.14 不锁。ExternalStore.swift:261-295 的 media()/login() 失败了不记；只有 refresh()（313 行）和 ExternalBrowse.swift:18 的 reachable 看 status，open()（598 行）、libraries()（ExternalBrowse.swift:58）都不看。
  [fix] login() 被 401 拒过，就在 ExternalSecret 里记一个 stale（进钥匙串，重开 App 也在），同时 status = .failed(.signIn)；media() 见到 stale 直接抛 .signIn，不发请求。被 403 拒的只记 15 分钟（可能是临时锁定）。用户在「登录信息」里连好，add() 写新的 secret，自然清掉。ServerViews.swift:46 的 ServerProblem 遇到 needsSignIn，把「重试」换成「登录信息」，直接打开那个弹层。
  [files] ["ios/Cuven/External/ExternalStore.swift", "ios/Cuven/External/ExternalModels.swift", "ios/Cuven/UI/ServerViews.swift"]
  [requests] 减少：口令失效后每个动作从 2 个变成 0 个。
  [risk] 只是令牌被作废、密码没变的，照旧自动重登一次，不受影响。
===== must | 不许下载的账户，App 照样给「下载」
  [today] 管理员关了下载的账户，详情页仍有「下载」，点了真能整部存下来，等于绕开服务器的限制。
  [evidence] EnableContentDownloading=false 时，官方的 /Items/{id}/Download 回 403（4.8、4.10）或 401（3.5–4.7）；App 取的是放片用的地址，服务器不拦，4.7 / 4.8 / 4.10 上 locate 照样拿得到、读得到。ExternalStore.swift:618 的 hasOriginal 只看是不是光盘。登录回应的 User.Policy 和 /Users/{id}（约 2 KB）里，3.5.3 到 4.10.3 都写着这一项；EmbyClient+Wire.swift:85 的 EmbySignIn、122 行的 EmbyUser 没读。
  [fix] EmbySignIn、EmbyUser 多读 Policy.EnableContentDownloading，存进 ExternalServer（可选值，老数据当作允许）。hasOriginal() 见到 false 就回 false，详情页和弧形菜单（Precache.offersDownload）自然没有这颗钮；locate() 也抛 .forbidden，正排着的停下。没挑过库的刷新本来就问 /Users/{id}（EmbyClient+Browse.swift:49），顺手更新；挑过库的每天多问一次。已经下好的照旧能放、能删。
  [files] ["ios/Cuven/External/EmbyClient+Wire.swift", "ios/Cuven/External/EmbyClient.swift", "ios/Cuven/External/EmbyClient+Browse.swift", "ios/Cuven/External/ExternalConnect.swift", "ios/Cuven/External/ExternalModels.swift", "ios/Cuven/External/ExternalStore.swift"]
  [requests] 没挑过库的 0 个；挑过库的每天多 1 个（约 2 KB）。
===== must | 服务器不让放时（不在允许时间、超过上限），说错原因还反复重试
  [today] App 说「尝试次数过多。请过几分钟再试。」，并自动重连 4 次。4.11 测试版新加的 PlanLimitExceeded 则说成「此影片已从服务器移除。」
  [evidence] 4.7 / 4.8 / 4.10 在允许时间之外，登录、浏览都正常，PlaybackInfo 回 200 {"MediaSources":[],"ErrorCode":"RateLimitExceeded"}；Emby 自己对这个码写的是「您的账户已超出…最大流传输限制」。EmbyClient+Stream.swift:81 把它当成 HTTP 429，不算 isFinal，Player.swift:1494 再试 4 次，每次 2 个 PlaybackInfo，共 10 个。4.11.0.27 在我那台不联网的服务器上每部都回 PlanLimitExceeded，pick() 落到 .notFound。
  [fix] ExternalError 加一种 refused（isFinal、不算 needsSignIn）。pick() 里 RateLimitExceeded →「服务器现在不允许此账户播放。可能已达到同时播放的上限，或不在允许的时间内。」；PlanLimitExceeded 和没见过的 ErrorCode →「服务器不允许播放。请联系服务器的管理员。」。NoCompatibleStream 照旧当 .notFound：五个版本上实测，它就是「那一份没了」。别用 IsPlayback=false 去躲 4.11 的限制（实测躲得过，但那是绕过）。
  [files] ["ios/Cuven/External/EmbyClient+Stream.swift", "ios/Cuven/External/ExternalModels.swift", "ios/Cuven/External/ExternalText.swift"]
  [requests] 减少：被拒的一次播放从 10 个 PlaybackInfo 变成 2 个；下载也不再隔一阵重试。
===== must | 偶尔一个 403，整台服务器就不见了，要重新登录
  [today] 刷新时碰上一次 403（防火墙、Cloudflare 拦了一下），名单里就写「需要重新登录」：搜索、合并不再问这台，自动刷新和下拉也跳过。服务器好了也不会回来，直到重开 App 或重输一次密码。
  [evidence] 反代让一个请求回 403 再恢复：App 的 status 停在 failed(forbidden)，reachable 里没有它，随后的自动刷新、首页下拉都发 0 个请求；换成 429、503 不会这样。ExternalText.swift:39 把 forbidden 算进 needsSignIn，ExternalStore.swift:313、ExternalBrowse.swift:18 据此跳过；设置里的「更新」点了是登录弹层（ExternalServersView.swift:196），密码要重输。
  [fix] needsSignIn 只留 signIn、untrusted；登录那一步被 403 拒的，由 login() 照「口令改了以后」那一条记。别的请求回 403：status 照样标失败，名单里写「无法更新」，不当成要登录；refresh() 像现在遇到 503 那样照常再试，搜索照常问它，「更新」点了就重试。
  [files] ["ios/Cuven/External/ExternalText.swift", "ios/Cuven/External/ExternalStore.swift", "ios/Cuven/UI/ExternalServersView.swift"]
  [requests] 一直 403 时，每次刷新片库试 1 个（和现在遇到 503 一样）；好了以后就是平常的一轮（3 个）。
===== should | 管理员限了外网码率，App 照放原文件
  [today] 账户限了外网码率（例如 2 Mbps），App 还是整份原文件地放，没有照管理员的意思办。
  [evidence] 头一问写着 EnableTranscoding=false，服务器没有别的路，只好说能直接取，EmbyClient+Stream.swift:38 注释里的本意落空。一起问（三个 Enable 都 true，anything 的 DirectPlayProfiles + conversion 的 TranscodingProfiles）：外网限 2 Mbps、片子 4.5 Mbps 时，4.7 / 4.8 / 4.10 都回 SupportsDirectStream=false、TranscodingUrl=master.m3u8（VideoBitrate=1616000）；没限、没超的（H.264、HEVC、AV1、XviD）都回原文件，没有转码地址。
  [fix] stream() 的头一问改成一起问，不带 CodecProfiles（实测不带也一样，免得服务器替本机判断放不放得了）。不能直接取、又有 TranscodingUrl 的，照它转码；限了又不许转码的，服务器仍回原文件，照放。第二问（只要转码的）挪到本机放不了、canConvert 要用时再发，ExternalPlayback 里 transcode 为空时先补问。
  [files] ["ios/Cuven/External/EmbyClient+Stream.swift", "ios/Cuven/External/ExternalPlayback.swift"]
  [requests] 减少：多数播放从 2 个 PlaybackInfo 变成 1 个；本机放不了的仍是 2 个。
  [risk] 转码占服务器的 CPU，画质会降；.strm 和光盘照原来分开问。
===== should | 不许播放的账户（EnableMediaPlayback=false），App 照放
  [today] 管理员关了播放权限的账户，在 App 里照样能放；Emby 自己的客户端会拦下来，说明白。
  [evidence] 服务器自己不拦：3.5.3、4.2.1、4.7、4.8、4.10 的 PlaybackInfo 都照给，4.7 / 4.8 / 4.10 取文件也是 206，家里外网一样。拦的是客户端：网页版的 playaccessvalidation.js 看 user.Policy.EnableMediaPlayback，不许就弹「此内容的播放受到限制」。这一项和「不许下载」在同一个 Policy 里，App 没读。
  [fix] 和「不许下载」那一条一起读、一起存进 ExternalServer。ExternalStore.open() 见到不许播放，就抛新加的 refused：「服务器不允许播放。请联系服务器的管理员。」；浏览、想看照旧。放之前不另外问，管理员改了权限，下次刷新跟上。
  [files] ["ios/Cuven/External/EmbyClient+Wire.swift", "ios/Cuven/External/ExternalModels.swift", "ios/Cuven/External/ExternalStore.swift", "ios/Cuven/External/ExternalText.swift"]
  [requests] 0 个（和「不许下载」共用）；不许播放的那次少发 2 个。
===== should | 防火墙拦了识别请求，说成「没有找到服务器」
  [today] 服务器前面的防火墙、Cloudflare 质询、只许指定 App 的规则回 403 时，添加页说「在此地址没有找到服务器。请检查地址和类型。」，人会以为地址写错了。
  [evidence] 本机反代试了三种（按 User-Agent 放行、Cloudflare 那样的质询页、只拦 /System/Info/Public），都是这一句。EmbyClient.swift:62 只记 .server 那类错，403 丢掉了，最后抛 notServer。503、429 说得对。
  [fix] identify() 把 403 也记进 worst（ExternalConnect.rank 本来就把 forbidden 排在 notServer 前面）。添加页这一步的 forbidden 说：「服务器拒绝了连接。它可能只允许指定的 App，请联系服务器的管理员。」User-Agent 和客户端名照旧报自己的（CuvenMax/版本、Cuven max），管理员可以照着放行，不冒充别的客户端。
  [files] ["ios/Cuven/External/EmbyClient.swift", "ios/Cuven/External/ExternalText.swift", "ios/Cuven/UI/ExternalServersView.swift"]
  [requests] 0 个。
===== should | 账户被停用、锁定、不许这台设备时，说得不对
  [today] 4.8 / 4.10 上说「此账户没有访问权限。」，看不出是哪一种；4.7 上说「用户名或密码不正确。」，人会去改密码。
  [evidence] 停用、只许别的设备、不许外网：4.8 / 4.10 登录回 403，正文跟着服务器的语言；4.7 回 401，正文是英文（「…currently disabled…」「User is not allowed access from this device.」「Forbidden.」），口令错才是「Invalid username or password entered.」。EmbyClient.swift:211 的 problem() 只看状态码。
  [fix] signIn() 这一步单独看：403，或者 4.7（识别时拿到的版本）回 401 且正文不以「Invalid user」开头 →「服务器拒绝了此账户登录。账户可能已停用、被暂时锁定，或不允许在此设备上使用。」；其余照旧。顺手把设备编号（ExternalStore.swift:83，存在 UserDefaults）挪进钥匙串：重装后还是同一台，管理员按设备放行的不用重来。
  [files] ["ios/Cuven/External/EmbyClient.swift", "ios/Cuven/External/ExternalConnect.swift", "ios/Cuven/External/ExternalModels.swift", "ios/Cuven/External/ExternalText.swift", "ios/Cuven/External/ExternalStore.swift"]
  [requests] 0 个。
===== should | 服务器换了域名，App 说不清，也不会自己跟上
  [today] 存好的服务器后来 301 到新域名，就一直「服务器暂时不可用」「无法更新」；添加时填了 http 旧地址、跳到别的 https 域名，也是这一句。
  [evidence] 反代实测：GET 跟过去，令牌按规矩去掉了 → 401 → 重新登录的 POST 停在 301（ExternalHTTP.swift:213）→ badResponse。每个动作白发 3–4 个，永远好不了。在「登录信息」里地址不改、重输一次密码就好了：identify 认出新域名，编号按 ServerId 算（ExternalModels.swift:109），片子和进度都在。
  [fix] media() 里 GET 跟到别的主机后 401，或 POST 拿到 3xx 时，identify(base) 一次。ServerId 一样、新旧都是 https → 换掉 base 再登录。原来是明文的 → 记成「地址变了」，「更新」那一行写「服务器的地址已变更」，点开是「登录信息」，新地址已填好，点「连接」就行。添加时明文跳到别的主机，也这样填好再问一次。
  [files] ["ios/Cuven/External/ExternalStore.swift", "ios/Cuven/External/EmbyClient.swift", "ios/Cuven/External/ExternalModels.swift", "ios/Cuven/UI/ExternalServersView.swift"]
  [requests] 只在换域名那一次多 2–3 个，之后回到平时；现在是每个动作白发 3–4 个。
  [risk] 明文来的跳转不能自动跟：半路的人能借它把密码引走。
===== should | 换线路（改地址）要重输密码，留空会拿空密码去登录
  [today] 公益服务器常给几条线路。在「登录信息」里只改地址时，密码格是空的；不重输就点「连接」，回「用户名或密码不正确。」
  [evidence] 读代码得出：ExternalServersView.swift:250 的 password 一律从空的开始，297 行对媒体服务器不要求填密码，458 行把空的原样拿去登录。服务器按 ServerId 认同一台，换了地址，编号、名字、挑过的库都不变（488–497 行），只差密码这一步。空口令那一次也算一次登录失败，会累计到锁定的次数里。
  [fix] 「登录信息」里密码留空、用户名没改、find() 认出来的 ServerId 和原来一样时，由 ExternalStore 从钥匙串取存着的密码去登录，不交给界面；ServerId 不一样的必须重输。密码格的占位字写「密码（不改可留空）」。没加密的提醒照样要问：454 行的 !password.isEmpty 也要算上存着的那个。有了这一条，就不另做「多线路」。
  [files] ["ios/Cuven/UI/ExternalServersView.swift", "ios/Cuven/External/ExternalStore.swift", "ios/Cuven/External/ExternalConnect.swift"]
  [requests] 和现在一样：识别 + 登录 1 个。
===== should | 存的是 http，服务器后来强制 https：请求翻倍，令牌还走明文
  [today] 能用，但每个请求都先往明文地址发一次（带着令牌），跳到 https 再发一次。
  [evidence] 反代在同一主机上跳到 https：刷新一轮 6 个（不跳时 3 个），放一部 12 个（不跳时 6 个）。存着的 base 一直是 http，只有重新连一次才会变（identify 会改，EmbyClient.swift:54）。
  [fix] ExternalHTTP.swift:206 的跳转回调里，同一主机从 http 升到 https 时，记下新的协议和端口；ExternalStore.sync() 成功后换掉 servers[i].base，存一次，旧连接关掉重开。令牌、编号、挑过的库都不动。
  [files] ["ios/Cuven/External/ExternalHTTP.swift", "ios/Cuven/External/ExternalStore.swift"]
  [requests] 0 个新的；换过之后每个动作减半。
  [risk] 端口也要一起换（8096 → 8920 / 443）；新地址先通了一次再存。
===== skip | 点头像登录
  [today] 没有，要打用户名。
  [evidence] /Users/Public 从家里问，回没隐藏的用户；从外网问（X-Forwarded-For 写公网地址），4.7 / 4.8 / 4.10 都回 []：新用户默认 IsHiddenRemotely=true。
  [fix] 不做：公益服务器在外网上，默认就是空的；家里的服务器打一次用户名就存下了。
  [requests] 0 个。
===== skip | 拿 API Key 当令牌登录
  [today] 没有。
  [evidence] 4.7、4.10 上拿钥匙当令牌，能浏览、能放、能报进度（/Users/Me 回 500，要另给用户编号）。普通账户看不到、也建不了钥匙（403 / 401）：它是管理员级的，管着全部用户。
  [fix] 不做：公益服务器的用户拿不到；在手机里存一把管理员钥匙，风险也大。
  [requests] 0 个。
===== skip | Emby Connect 登录
  [today] 没有。只用 Emby Connect 的人，要请管理员给一个本地密码。
  [evidence] 官方文档（https://dev.emby.media/doc/restapi/Emby-Connect.html）：拿邮箱密码去 connect.emby.media 换 ConnectUserId，取各台服务器的 AccessKey，再到服务器 /Connect/Exchange 换本地令牌，每次连接都要换；服务器那边要先绑定。4.7 / 4.8 / 4.10 的接口说明里都有这一条。
  [fix] 不做：要把另一个网站的密码交出去，多一套登录和续期；公益服务器一般发本地账户，用不上。真有人要，再照文档加在添加页里。
  [requests] 做的话每次登录多 3 个。
===== skip | 4.6 及更早的版本：几处小差别
  [today] 能登录、能看，几处不全。
  [evidence] 用 App 的代码跑了 3.5.3、4.2.1、4.4.3、4.6.7：登录、翻库、搜索、季集、取流、报进度都正常。差别：AnyProviderIdEquals 一次写几个编号，4.2–4.6 只认最后一个；4.2、4.4 的列表只给一个版本（4.2 上单条接口给得全）；3.5、4.2 不解设备名的百分号编码，后台显示成 %E5…。
  [fix] 不做：4.6 停在 2021 年。影响只有聚合搜索少标几部、少一个版本、后台的设备名难看；要补只能一个编号发一句，对大服务器不划算。
  [requests] 做的话每次搜索多几个到几十个。
===== skip | 在家用内网地址、在外用外网地址，自动切换
  [today] 一台服务器只存一个地址，换了要自己改。
  [evidence] ExternalServer 只有一个 base（ExternalModels.swift:44）。/System/Info/Public 有 LocalAddress / RemoteAddresses，可是靠不住：18310、18320、18330 三台都是空的，4.11 那台给的是它所在机器的内网地址。
  [fix] 不做：公益服务器报的内网地址，在用户那边连不上，每次都白等一次。有了「改地址不用重输密码」就够用。
  [requests] 0 个。
  ?: iOS 上跟着跳转的 POST 会不会丢正文：Linux 的 URLSession 会丢（http 跳 https 时 PlaybackInfo 的正文是空的），ExternalHTTP.swift:215 写了补回，真机没试。把 base 改成 https 之后就碰不到了。
  ?: 同时播放上限（SimultaneousStreamLimit）：设成 1，几台设备真拉流（4.7 / 4.8 / 4.10）、真转码（4.7 / 4.10），服务器都没拦（测试服务器没有 Emby Premiere、不联网）。超限时回 RateLimitExceeded，是按服务器程序里的日志文字和官方文案推的。
  ?: 4.11 测试版的 PlanLimitExceeded：我那台容器连不上 Emby 官网，日志里先是验证设备那一步连不上，接着就回了它；联网的服务器什么时候会回、第三方 App 算不算名额，没试，发布说明里也没找到。
  ?: 放片被拒后自动重连 4 次、共 10 个 PlaybackInfo，是读 Player.swift 算出来的；播放器那一层没法在 Linux 上跑。
  ?: 真的 Cloudflare 和防火墙没试，都是本机反代装出来的；「外网」是用 X-Forwarded-For 模拟的。
  ?: Emby Connect 只读了文档和接口说明，没有真的登录过。
  ?: 账户锁定的准确时长：只知道锁上后 8 分钟再试已经解开。
