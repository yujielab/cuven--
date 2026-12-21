/**
 * Cuven 请求添加 Worker（tj.cuven.us）v3.4
 *
 * v3.5.2 一整个来源变慢（PikPak 的「关联应用」一个月只能用 25% 的下载流量，超了每个文件约 100 KB/s，到下月 1 日）
 *   · 量出来的才算：一天里同一个来源有 3 部（6 小时内没见过它快的话 2 部）每个文件都不到 0.5 MB/s → 用 pikpak-probe 掐表核一下 → 记 pk:slow（state.pkSlow）
 *   · 只有一个来源慢：新的、在传的马上改走另一个，不再一条一条等 30 分钟、歇 4 小时；两个都慢：像流量用完那样停着等，每天试一次，快了走分批放行；
 *     下月 1 日、换账号自己作废。原生接口明明快、传着还是慢 = VPS / Dropbox 那头的事，不怪来源
 *
 * v3.5.1 认得传输 925 的「在换 PikPak 账号」（503 { code: 'switching' }）：等一分钟再来，不算出错、不计熔断、不换规格；换号时被停掉的作业不算次数，
 *   批量里的先核对，换完照 3.4.5 重推。传输换完、这边的账号还没存的那几分钟里「找不到」也不算。老版本传输没有这个 code，照旧
 *
 * v3.5 一个月没人看也不停下来等人（README「没人看的时候」有整张表）
 *   · 失败的按原因码自己重来（REV）：隔多久、同一步重来 / 清掉 Dropbox 那份重传 / 换下一个规格，都有次数上限，读掉的字节接着算（burnMax 照旧）；
 *     「没资源」的隔 1 天到 14 天看一次索引，有没试过的新规格才重来。同一部后来又有了新的请求的，旧的不再动
 *   · 机密 / 账号不对（影片库、传输回 401 / 403，没配口令，PikPak 登不上，rclone 没有这个远端）：原地等，10 → 30 分钟看一次，改好了自己接着；
 *     以前 20 次就判失败、在传的批量被当成传完了
 *   · 来源没了（/auto 被删、文件被清）：同一个规格最多重推 2 次，再换规格
 *   · 清 PikPak 一直清不掉：文件已经到了，照常上架；等发行的不因为出错判失败
 *   · 同一步最多待 14 天（等流量恢复的 35 天），到了就放弃这一次、照原因码重来
 *   · 片库口令对不上 / 锁着：接着催，每 6 小时一次、最多 14 天。copyHold 24 小时自己放开（hours: 0 = 一直）
 *   · tj_kv 过期的、tj_log、tj_batch 每小时清一次
 *   · 给 App：可选字段 hintCode / hint（为什么在等，不带内部信息）；自己还会重来的失败先不算失败；/app/flow 的说明不带网盘名
 *
 * v3.4.5 换 PikPak 账号补漏：探流量跳过旧账号上的（在新账号上是 404，探不通、间隔白白往上加）；批量没在传的话拆开，旧账号上的成员去重推；
 *   核对时来源不在了的认得（单个、批量两种回法）；「要人机验证」的记号也作废；以前传过一半的重推以后按大小认，不整份重传
 *
 * v3.4.4 控制面板在手机上：请求列表在窄屏改成一条一张卡（以前表格把整页撑到 700 宽、缩小显示，「规格 / 名字」那一列看不到）；
 *   手指点的地方至少 44 高、输入框 16 号字（iOS 不再放大页面）；留出安全区（iPhone Duo 折起时侧边那一列、横屏的刘海）；横着拿时顶栏不固定。
 *   正在改设置时，15 秒一次的自动刷新不再把没保存的冲掉
 *
 * v3.4.3
 *   · 流量恢复后分批放行（pk:rel）：先放 1 部去试，真的读到 100 MB / 传完一部没再报流量用完 → 再放 5 部 → 又有一部读到了 → 在传的不超过
 *     面板的并行传输数，每轮补。有人请求的排在自动拉片前面，同样的话小的先；试的那部一直没动静，每 15 分钟多放一部。中途又报用完：马上停止放行，
 *     间隔接着往上数。没轮到的写「流量恢复了，排队放行，前面还有 N 部」（state.reqs[].release、state.pkRelease）
 *   · 换了 PikPak 账号：流量记号作废、走同一套分批放行；旧账号上的重推也分批（不超过 PikPak 同时云下载的位子）；/auto 的文件夹编号一起作废
 *   · 额度接口：线上 transfer.download 的两个数都是 0，改成挨个找有数的那一层；会员到期时间不再当成流量重置时间
 *
 * v3.4.2：管理员添加剧集带 want: N（至少要几集）：标题写着总集数、又不到 N 的规格不要（建的时候、之后重取版本表都筛），标题没写的核对整季时按 N；
 *   state 带 forceAdd: 1（片库自己补齐看到它才用 force / want）
 *
 * v3.4.1
 *   · 单条下载量封顶：每次作业实际读的字节（成功、失败、停掉的都算）累加到 r.d.burn，超过这一部大小 3 倍就停下，写「重下太多次」，
 *     等 24 小时或者人点「现在」/「重试」。防烧流量的最后一道，和别的规则无关；批量按成员大小摊
 *   · cfg.copyHold = { why, at }（控制台写、清）：停掉 tj 自己起的传输作业、不开新的；云下载、清洗、凑批的计划照常
 *   · 只有一个 Dropbox、装不下全部时：先来先进，和「小的先进」比，哪个进得多用哪个
 *   · 批量太慢：同一个作业跑满 30 分钟、近 30 分钟平均不到 2 MB/s、还要 3 小时以上 → 换一次来源；换了 30 分钟还慢 → 停掉，传完的先上线，
 *     剩下的单个传。流量用完、要人机验证时不换到原生接口（也就不动它）
 *   · 推送时记下是哪个 PikPak 账号推的（r.d.acct，散列的前 8 位）：换了账号，旧账号上的文件找不到了 → 忘掉，同一个规格重推，不算试过
 *   · 管理员添加带 force: 1：片库里已有也照样下（补缺的集）；/admin/api/req 新动作 reset：回到排队、试过的规格清零、旧文件丢掉、保留申请人
 *   · state.reqs[] 多了 wait（throttle / captcha / space / traffic / hold / burn / auth）、restUntil
 *
 * v3.4（用户：「后台应该是高度自动化的……99%的时间人工应该不需要介入」）：外部的限制不当成自己出错，停下来的都会自己接着走
 *   线上 12-20 起 PikPak「本月下载流量」用完（4.01 / 4 TB），没有一处认得，一天多里又涨到 8.67 TB。查日志：三部剧每 20 分钟一圈
 *   「dropbox: 腾出空间了，接着传」→ 整份从 PikPak 重读 → insufficient_space，来回 178 次（信了 rclone 报的剩余空间）
 *   · 流量用完（monthly_download_size_exceeded /「Downstream Traffic X T has exceeded the limit Y T」）：PikPak 接口、传输接口、rclone 作业
 *     报的归成一种（原因码 pk_traffic），记在 pk:traffic（state.pkTraffic）。不开新的传输 / 批量，等着的不算出错、不耗次数、不换规格；
 *     推送、云下载、清洗、改名照常走。cfg.overTraffic = 'webdav' 时改成走 WebDAV 接着传（线上实测 WebDAV 没被拦；默认 'hold' 不传）
 *   · 清洗卡住的原因：「读单个文件」（GET /drive/v1/files/<id>）会顺带取下载链接，流量用完就报错。用完时改从目录列表里找（pkFile 的 parents）
 *   · 自己恢复：问一次单个文件的详情（不花流量）；是 rclone 报的、问不了的再用传输的 pikpak-probe（2 MB）。间隔 30 分钟 → 6 小时，
 *     跨月、到了重置时间、换了账号马上探。恢复了叫醒等着的；因为流量被判失败的一次两条放回去，每条最多 3 次
 *   · 额度（state.pkQuota）：每小时问一次，算照这几天的速度哪天用完；问不到就按这个月传完的字节估
 *   · 暂停可以带时间：cfg { paused: true, pausedHours: N } → pausedUntil，到点自己恢复
 *   · Dropbox 空间：只有一个目标也看；配额是硬上限（用量到配额 = 剩 0，不信 rclone 溢出的剩余），没报配额 = 不知道（不拦）。
 *     报过 insufficient_space 的目标记进 sp:full：30 分钟 → 6 小时才放一部去试，真的多出空间或传成功了就清掉
 *   · PikPak 空间：剩的装不下就先不推；Dropbox 授权出错（团队令牌、令牌失效）等着，30 分钟 → 6 小时再试，一周才判失败；
 *     同一部反复整份重读超过 3 倍大小：歇 6 小时起；因为 Dropbox 满、依赖连不上被判失败的，好了也自己放回去
 *
 * v3.3.11（用户：「又提示人机验证了检查」）。配传输 920（/api/link/pikpak-probe）
 *   · 「要人机验证」的记号以前只有走原生接口的补传传成功一次才清；被拦过的都改走了 WebDAV，没有要走原生的就一直挂着，
 *     控制台一直提示（线上 12-19：15:41 以后原生接口早就恢复了，16:40 还在提示）。现在被拦（或上一次探）过去 30 分钟、
 *     没有走原生接口的在传，就自己探一次原生接口（从一部还在 PikPak 上的里挑最小的文件读最多 2 MB 到内存）：
 *     读到了 = 恢复了，清掉（控制台跟着收）；还拦着 = 再等 30 分钟。记号多记 since（连着被拦了多久，控制台按它决定要不要叫你）
 *   · PikPak 给文件限速（同一个文件反复下过以后：WebDAV 0.1 MB/s、原生 0.3 MB/s；别的文件照样 10 MB/s 以上。线上三部
 *     30–78 GB 的 REMUX 照这样要传 3–9 天）：单个传输开了 30 分钟，平均和这会儿都不到 0.5 MB/s、还要 12 小时以上 →
 *     停掉，歇 4 → 8 → 16 → 24 小时再传，换另一个来源（原生接口 ↔ WebDAV）；不算出错，歇着不占路数、不挡开批
 *
 * v3.3.10：名字开头只剩标点的（传输 919 以前，只有中文名、中文名带全角逗号的「许愿吧，精灵…」改出来是「，.2160p.DV…」），
 *   还在等待凑批（没开传）的：用请求的中文名补上标题、剧集补上 Sxx，在 PikPak 上改一次名
 *
 * v3.3.9：改名时带上季号（剧集）：传输 919 在名字里认不出季号（只写了「全13集」）时用它补上 S01
 *
 * v3.3.8：「排队的单个传输」只算还没开作业的（在传的每分钟问一次进度，next 总在 10 分钟以内，3.3.7 把它们也当成排队，
 *   线上三部在传的大文件挡着开批）
 *
 * v3.3.7：单个传输在传时不再一律等它们传完才开下一批（线上：两部 60 GB 的 REMUX 走 WebDAV 0.1 MB/s，22 部等着）——
 *   和接力一样看共用预算：空出 relayFree（8）路以上就开，transfers = 空出的。排队的单个补传里，等人机验证、等空间的不算；
 *   单个传输的名额（vpsSlots）已经满了时，排队的也挡不住批量（它们反正得等在传的那几个传完）
 *
 * v3.3.6：去试原生接口的那一部（被拦 30 分钟以后放出去的）15 分钟没有一个字节 = 还拦着：被拦的时间记成现在（再等 30 分钟），
 *   它自己按 3.3.4 先走一次 WebDAV。以前不记，它停掉以后又被当成去试的那一部，一直在原生接口上来回
 *
 * v3.3.5：原生接口在等人机验证时，走原生接口的补传 nativeStall（15 分钟）一个字节都没有 = 多半也被拦了：停掉，
 *   按 3.3.4 的规矩先走一次 WebDAV（以前要等 60 分钟的看门狗，期间文件夹一部占 4 路）
 *
 * v3.3.4：原生接口在等人机验证时，被认成「WebDAV 打不开（404）」只能走原生接口的补传先改走 WebDAV 试一次（已经传过去的按大小认）；
 *   WebDAV 也打不开（failed to open source object）再回原生接口排队。批量作业因为人机验证出错（captcha_invalid 也带
 *   「failed to open source object」）不再记成 404（线上 #92、#93 就是这样被困在原生接口上的）
 *
 * v3.3.3：批量收尾、PikPak 人机验证时不再把并行路数占满（线上：批量 #21 只剩 1 个 33 GB 的文件 0.1 MB/s，22 部等着开下一批）
 *   · 这一批的作业列完了（传完过一个文件，或者作业开了 5 分钟以上）就按「还剩几个文件」算它占几路；以前要传完过一个才信，
 *     重开的作业只剩一两个大文件时一直按 8 路算，下一批接不上
 *   · 拖尾：作业里只剩 2 个以内的文件、按这会儿的速度还要 6 小时以上，连着 30 分钟都这样 → 停掉作业，这一批照常核对：
 *     传完的成员先上线，没传完的单个补传（不再挡着同一批的其他成员和下一批）
 *   · PikPak 要人机验证时，要走原生接口的补传：上一次被拦以后 30 分钟内都不开，之后一次只放一部去试，过了才放其他的
 *     （以前 6 部一起开，每部卡 15 分钟才报错，两部文件夹就占掉 8 路）
 *
 * v3.3.1：从 PikPak 下载被它的风控拦了（captcha_invalid、unauthenticated / please re-login）：记下 state.pkVerify（控制台告诉你
 *   用这个账号在 PikPak 的 App / 网页登录一次过验证），这一条 30 分钟后再试、不算出错次数（以前三次就判失败，再被当成「授权失效」）；
 *   原生接口下载成功一次就清掉
 *
 * v3.3（用户：「剧集应该跟随文件夹，容量不足的时候应该整组切换到另外一个 dropbox，不允许分离，不然后续人工不好整理」
 *   「使用 dropbox 备用空间时通知我：已经使用备用空间未合并请确认人工合并完成」）。配传输 917（/api/link/drop）
 *   · 主 Dropbox 优先：按顺序（主的、备用的按传输设置里的顺序）挑第一个装得下的（3.2 挑剩得最多的，会先往备用里塞）
 *   · 一部剧一组（同一个 tmdb 的几季，还在下载的也算）：一组一个目标，按整组的大小挑；新来的季跟着组走
 *   · 组的目标装不下了：整组没落地的一起换到下一个装得下的（在传的停掉、整个文件夹重传，旧的那半份新的核对一致后删）；
 *     同组有季已经落在备用里没合并：放那儿，装不下就等（不分开放）。传到一半满了（insufficient_space）也是整组换 / 等
 *   · 合了批也一样：一批一个目标，按组凑；去别的目标的组下一批
 *   · state.spare：用了备用空间、还没合并的（按备用分：落地了几部 / 多大、还在往里传几部）；/admin/api/spare { act: 'merged' } 记合并完成
 *     （先看备用的 /auto 里还在不在，还在的回给控制台；force 一起记）；落在备用里的记在 tj_spare 表（核对一致那一刻记、合并完成记时间）
 *   · 3.2.1 的「定了目标的不凑批」去掉：按组凑批时定了目标的跟着自己的目标走
 *
 * v3.2.1（复查 3.2）：定了目标的请求（进过批、被重试退回凑批的）不再凑批、单个接着传到原来那个（一批只有一个目标，凑进别的批会换目标、
 *   传了一半的那份没人管）；目标被从传输设置里拿掉了（传输回 400「dst 不对」、会一直卡着）→ 改回主目标；批量核对按批次 + 目标分组
 *
 * v3.2：多个 Dropbox 目标（用户：「允许设置多个 dropbox 以提供更多空间」「仅传输」：片库 / 播放不动）。配传输 915：ping 的 caps 有 'dst'、
 *   dsts（主目标在第一个）；copy / batch-copy / verify / batch-verify / exists 收 dst；/api/link/about 回 dropboxes
 *   · 每 10 分钟问一次各目标剩多少（tj_kv 的 tf:space），减掉已经分到它、还在 copy 的预计字节
 *   · 开批（含收尾接力）给整批挑一个：剩的 ≥ 预计字节 × 1.1 + 20 GB 的里面挑剩得最多的；都装不下就不开（state.spaceFull）
 *   · 单个传输第一次传之前给自己挑一个；已经有 dst 的永远不换（补传、核对、发行检查都用它）
 *   · 3.2 以前的请求 / 批次、补传（没有 dst）= 主目标、不带 dst；传输不认 dst、只配了一个目标、不知道各剩多少：什么都不带，和 3.1 一样
 *   · state：batches[].dst、space: [{ remote, ok, free, total, assigned }]、spaceFull；App 的接口不变
 *
 * v3.1.3（用户要求「自动化系统传输任务不要广播给所有用户」）：/app/flow 只给和这个人有关的——批量只给里面有他自己请求的那一批
 *   （两批同时在传时给有他的那一批），凑批进度只在他自己有等着凑批的时候给；App 不用改（gate / batch 为 null 就不显示）
 *
 * v3.1.2（审查）：面板把并行传输调到 4 以下时，文件夹补传要的路数封顶到 B（以前永远凑不出 4 路、一直排队）；
 *   推进前就算好单个传输占的路数（推进里 forget() 删了 kind 时不再算错）
 *
 * v3.1.1：/admin/api/state 里互不依赖的十几次读（D1 / KV）一起发，控制台「请求添加」页从 4–6 秒变快；回包一字不变
 *
 * v3.1：共用并行预算（线上实测：批量 #19 传了 13 / 15 个文件以后只剩 2 个 4K REMUX 在传，每个约 5 MB/s 还要 3 小时；
 *   rclone 往 Dropbox 一个文件不能多线程，每一批至少要「最大那个文件 ÷ 5 MB/s」。以前严格轮流（批量 → 单个补传 → 下一批），
 *   VPS 能跑 16 路，大部分时间只跑 2 路）
 *   · 预算 B = 面板的 xfers（默认 16）。用了的 = 在 copy、有作业的批量各自的 inflight（实时进度 3 分钟内、CheckFirst 核完了时 = 还在传的文件数，
 *     最多它开批时的 xf；不然按 xf 算）+ 在跑的单个传输（文件 1 路、文件夹 4 路）
 *   · 单个传输：批量在传时空得出它要的路数、VPS 同时传输没满就开（以前一律等批量传完）；文件夹补传在传输 914（caps 有 xf）时带 transfers: 4
 *   · 收尾接力：一批在传、空出 relayFree（8）路以上、没有排队 / 在跑的单个传输、凑批条件照旧 → 下一批接着开，transfers = min(B, 空出的)，
 *     记在 b.d.xf；同时最多 2 批（库里的保险改成「在 copy 的还是这一轮看到的那几批」）。什么都没在跑时空出的 = B，和以前一样
 *   · batchStep 每轮问所有在 copy 的批量（最多 2 批）；没作业的（看门狗停掉、作业丢了）别的批在传时空出 8 路才重开
 *   · 显示：有作业的批量成员不再写「排队」；state.batches 列出在 copy 的全部（state.batch 照旧）；slots.budget = { B, used, free }
 *   · 批量的作业报 404（failed to open source object: Not Found）：第一次补传就从 PikPak 原生接口拿（以前第二次才换）
 *
 * v3.0：少失败、失败了能自己好，给控制台的自动处理更好用的数据（只加字段和接口，App 用的接口一个字没动）
 *   · 「整理并核对整季一直出错：directory not found」：整理、核对整季走 rclone 的原生 pikpak 后端，rclone 给 PikPak 的名字做转写
 *     （全角 ：？＊｜ 这些、开头结尾的空格、结尾的点），名字里本来就有这些字符时原样交给它就找不到。下完先把名字改安全（pkSafeName）；
 *     传输还是说找不到（healMissing）就按文件编号问 PikPak：不见了换规格、名字不对改过来、不在该在的地方挪回去、
 *     /auto 下面有两个 ram2（PikPak 允许重名）就挪回 /auto；一个规格最多纠正 4 次，然后换规格；为这个换掉 2 个规格判失败 dir_missing
 *     名字、位置都对、只有一个 ram2 = 多半是 VPS 上 rclone 的 pikpak: 远端和这边登的不是同一个账号（线上实测：换了 PikPak 账号，pikpak: 还登着旧号）：
 *     不挪、不换规格，原地等 5、10、20、30… 分钟（hold: pk_mismatch），远端修好了下一次就过；等 8 次还不行失败 pk_mismatch
 *   · 「该帖没有种子附件，也没有磁力链接」：记进 tj_kv 的 bad:tid（7 天），所有请求拿规格时都跳过它，全是这种的直接失败、一次都不推
 *   · 失败带原因码 r.d.code（fail 的第三个参数；没给按原因文字归类 failCode）：nores、pk_mismatch、pk_full、dropbox_full、auth、dir_missing、
 *     verify、rename、stall、vps、dep、internal、other。/admin/api/state 每条多 code、hold（卡在账号 / 依赖上的原因）、parks
 *   · GET /admin/api/failed?days=14：这几天失败的全部（最多 1000 条），带原因码、最后 5 条日志
 *   · POST /admin/api/req 收批量 { ids, act }，每条照单条的规则，回每条的结果
 *   · 能自己好的先不判死（park）：VPS 反复重启丢作业、传输卡住、传输出错（Dropbox 满、授权、找不到除外）先退避 30、60 分钟自己再来，
 *     一条最多 2 次；改名一直不成：文件夹还在原处、没挪一半就照原名往下传（发行名只是名字）
 *
 * v2.9：智能凑批（用户要求：「有的时候所有用户加起来的请求也没有凑满 16 个，所以需要智能调整来解决」）
 *   · 原因：凑批固定要 batchMin（16）部。所有人加起来不到 16 部时，2.6 的退路只在「前面什么都没有了」「这几次提交都清洗好了」才马上开；
 *     只要前面还有一部在下载（哪怕是要好几个小时的慢种），或者等着的是老版本 App 一部一部提交的（bid = 0，不算「这一次提交」），
 *     清洗好的就一直等到最早的一部等满 30 分钟（老版本 10 分钟），等的是永远不会来的那几部。App 上一直是「满 16 部开始批量传输」
 *   · 改成按有效的凑批数开：need = clamp(等着的 + 预计赶得上的 + 预计新来的, 1, batchMin)，等着的够 need 就开（gatePlan）
 *       - 预计赶得上的：前面下载 / 清洗 / 核对整季 / 改名中的、刚进 ready 还没加追踪码的（长时间退避的照 2.6 不算），
 *         预计在「最晚开批」（最早的一部等满 batchWait，老版本 10 分钟）之前清洗好、加好追踪码的。云下载有进度的
 *         按下载的速度往后推（stDownload 记下的 pmax），再加清洗的那几轮（gateEta）；云下载还没有进度的不知道多快，照 2.8 当它赶得上
 *         （复查改了：速度量到最后一次有进度为止、停住 10 分钟的不等、排队中的按 PikPak 的位子和 10 分钟算，见下面「v2.9 复查」）
 *       - 预计新来的：最近 2 小时平均每分钟几次提交（请求中心一次提交算一次：一个人一次提交 18 部不等于以后每两小时来 18 部）
 *         × 离最晚开批还剩的时间（扣掉一部新请求从提交到清洗好最少要的 10 分钟），向下取整
 *         （复查：一个人一部一部提交的 10 分钟之内算一次）
 *   · 硬上限不变：最早的一部最多等 batchWait（老版本 10 分钟）；2.6 的两条退路（前面没有了、这几次提交都清洗好了）照旧先看，
 *     所以智能凑批只会比 2.8 早开。只有一处会晚（最多 3 分钟、也不过最晚开批）：只有 1 部、预计 2 分钟里还有一部清洗好 → 等它一起，
 *     原因 = 一部一批开出去，下一部就要等这一批传完才开下一批（一次只跑一批）。开了就是一批，不回头改
 *     （复查：以前写「最多 2 分钟」，其实没有记性、能一直等到最晚开批；现在只等到这一部进等待凑批以后 4 分钟）
 *   · 省：前面的那几行（几列，不读整行）和来速是同一条语句；来速一轮只算一次（c.memo.arrive），按编号倒着取最新 64 行，不读整张表。
 *     一轮下来比 2.8 最多多一条 D1 语句（一批在传、开不了批的时候顺手算一份凑批计划给 App 看，一轮一次），子请求一个不多
 *   · App / 面板：/app/flow 的 gate、我的请求里等待凑批的 wait 的 need = 有效的凑批数（「已凑 x / need」说的是实话）；
 *     gate 多三个字段（老版本 App 不认也没关系）：full = 固定的凑批数（batchMin）、launchBy = 预计什么时候开（凑满的时刻和最晚开批取早的）、
 *     why = 一句话为什么是这个数。凑批计划每轮算一份，跟着 tick:last 存（不多写一次），App 来问只多读一行；定时任务 5 分钟没跑就照 2.8 给
 *   · 面板「智能凑批」开关（默认开）：关了和 2.8 一模一样（同样的查询、同样的判断，gate 也只有 2.8 的那几个字段）
 *   · VER 改成 tj 2.9：/app/years 的两条缓存 key 带版本号，部署以后重问一次影片库（和缓存过期一样，最多 20 次）
 * v2.9 复查（审查结论十条，都认了；只改这个 Worker 的凑批，接口、D1 的表不变，老版本 App 照旧，关了智能凑批照旧是 2.8）：
 *   · 停住的下载当成赶得上（gateEta）：原因 = 0% 的一律「不知道多快、赶得上」，停在 99% 的按开始下载以来的平均速度推、停一分钟只往后推
 *     0.01 分钟 —— 死种（2 小时才换规格）、卡在 99% 的让每一批都等满 30 分钟（老版本 10 分钟），正是用户说的「等永远不会来的那几部」。
 *     改成最后一次有进度（stDownload 记的 pat；还是 0% 的从开始下载算）到现在超过 dlQuiet（10 分钟）= 停住了，凑批不等它
 *   · 剩余时间把没看的那几分钟也乘上 (1 − p) ÷ p（gateEta）：原因 = 进度 50% 以下 3 分钟才看一次，开始 1 分钟就到 10% 的（还要 9 分钟）
 *     被算成 38 分钟、当成赶不上，先开了一批小的，它们要等这一批传完（比 2.8 还差）。改成速度量到 pat 为止：
 *     剩下的 =（pat − 开始下载）×（1 − p）÷ p −（现在 − pat）；停住的交给上一条
 *   · 排队中的一律当赶得上（gateEtas）：原因 = PikPak 的位子被几个小时的慢种占着的、推送卡在影片库 / 论坛账号上的（pushHold 10 分钟一等，
 *     next 从来到不了「长时间退避」的 10 分钟以上）、离最晚开批只剩 5 分钟才提交的，都让凑批等满 30 分钟。
 *     改成 pushHold 记下 r.d.wait = 'hold'（排队中的，和等位子的 'pk' 同一个字段，凑批不等它）；别的从推得出去的时候
 *     （有空位就是现在，没有就等正在下载的一部下完）起至少 arriveLead（10 分钟，和「预计新来的」一样），轮不到位子的不等
 *   · 离最晚开批只剩几分钟时丢下按粗估「只晚一点」的（gatePlan）：原因 = 核对整季粗估 5 分钟、离最晚开批 4 分钟的那一季被当成赶不上，
 *     先开了，省下不到 4 分钟，那一季（估得悲观的话本来赶得上）要等这一批传完。改成离最晚开批不到 smartGain（5 分钟）时，
 *     预计只晚 5 分钟以内的也算赶得上，让最晚开批去开；晚得多的（要几个小时、停住了）照样马上开
 *   · 要靠新来的、不知道多快的才凑得满时 launchBy 一律写最晚开批（gatePlan）：原因 = 来得很密时 need 一轮一轮往下掉、20 分钟左右就开了，
 *     App 上一直写着 30 分钟。改成预计开批的那一刻：前面赶得上的到齐、预计新来的降到 0（离最晚开批不到 arriveLead + 1 ÷ 来速）的时候，
 *     或者凑满 full 的时候，取早的，不过最晚开批
 *   · 只有 1 部时的「等它一起」没有记性（gateSmart）：原因 = 计划一轮一算，「马上清洗好」的那一部老是没好（改名作业一直在跑、每轮都到期；
 *     预算不够没推进到它），这一轮末尾那一次凑批又没看（一轮跑过 22 秒），这一部就一直等到最晚开批，比 2.8 晚快 30 分钟。
 *     改成只在它进等待凑批 soloHold（4 分钟）以内这样等
 *   · 来速被一个人一部一部提交的一阵撑大（gateRows）：原因 = bid = 0 的（老版本 App、Windows 一次一部、面板）一部算一次提交，
 *     一个人十几分钟里加了 20 部，后面两个小时里每一批都当「还会来好几部」多等十几分钟。改成同一个人（users 的第一个）
 *     arriveBurst（10 分钟）之内的算一次，还是同一条语句
 *   · 头几条 2.9 测试走的都是 2.6 的退路、开 / 关一样，没测到智能凑批本身：测试补上「前面赶得上的到齐了、同一次提交还有一部赶不上」
 *     按智能凑批开的那一条；README 写明来速只算在 need 里：前面没有了、这几次提交都好了，来速再高也不让它多等（代码本来就是这样）
 *   · 一批在传、不知道它还要多久（rclone 没给剩余时间、b.d.live 停在几轮以前）时照样给凑满 / 最晚开批的时刻（gateShow）：
 *     原因 = 可能比这一批传完还早、甚至已经过了。改成挡着的那件事不知道什么时候完就不给 launchBy（单个传输在传 / 排队也一样；
 *     VPS 熔断按熔断到几点）。面板「预计 / 最晚」以前看 full，计划旧了照 2.8 给的硬上限也写「预计」，改成看 why
 *   · 用量不变：子请求一个不多、D1 语句一条不多（前面那几行多取两列 pat / wait，来速那一行多一个 json_extract，同一条语句）
 *
 * v2.8.1：按年份列（/app/years 的每一格、/app/catalog 带 year）问影片库的 /api/catalog 多带 ystrict=1：原因 = 影片库按「任何一个发行帖的年份」筛（r.ys），2020 那一页 24 部里只有 7 部是 2020 年上映的、total 虚高，App 在本机按年份筛完剩没几部；改成要影片库只给这一年上映的（老版本影片库不认，照旧宽的、App 照旧在本机筛）；VER 跟着改，/app/years 两条缓存 key 带版本号，部署前缓存的宽格子不再用
 * v2.8.1 复查（审查结论两条，都只改 README 和测试，代码不变）：
 *   · 部署顺序：原因 = 格子（yearsCells）只存 items / n / pages / total，不记影片库筛没筛严（回包里的 ystrict:1 不存），两条缓存 key 只带
 *     这一个小时和 VER；README 却写「哪个版本先部署都行」。先上 tj 2.8.1、影片库还是 v7.2 的话，那几分钟缓存下的宽格子（key 已经是 tj 2.8.1）
 *     影片库升级到 v7.3 以后照旧用到过期（每个区域最多 5 分钟），换版本号只扔掉 tj 2.8 的格子。改成 README 写明先部署影片库 v7.3、再部署 tj 2.8.1
 *     （这样一次宽的都不给），反过来最多 5 分钟；不改代码（记下 ystrict、宽的少放一会儿，老版本影片库每格就要多问好几倍）。测试钉住这个窗口
 *   · 搜索带了像年份的 year（/app/catalog?q=…&year=2020）也带 ystrict=1（只看 year 像不像年份），README 写成了「搜索照旧不带」：改成「不带 year 的搜索」，
 *     测试钉住 q + year 带 ystrict=1（App 现在不会两个一起带）
 *
 * v2.8：用上影片库 v7.2、传输 Worker 911 新给的几处（回包里没有这些字段 = 老版本，照 2.7 原样走；D1 的表不变，App 老接口不变，多一个 /app/years）
 *   · 推送幂等：推送结果不明（影片库回 unsure）或者这一下调用暂时性失败（超时、断线、5xx），记下 r.d.pushTry = { tid, btih, at }；
 *     下一次推同一个规格带 check: 1，影片库先在 PikPak 的任务列表里找（按它自己记下的任务编号、重新从帖子里取的 info hash 和名字；
 *     这边一起带的 btih 影片库 v7.2 不看，见下面「v2.8 复查」），找到就认领（adopted，和推成一样往下走），
 *     不再建第二个云下载任务。记着的那个规格优先推（版本表 6 小时一刷，顺序变了也先把它对清楚）
 *   · 推送带 deadlineMs（34 秒，比这边等影片库的 40 秒短）：影片库快到点就不再去建任务、回「稍后再推」，不会那边建成了、这边超时
 *   · 影片库 409（源闸门忙，带 Retry-After）：不算熔断的失败、不算出错次数，照 Retry-After 再来（最多 2 分钟）
 *   · 推送回 404 gone（文件夹被删了）：清掉缓存的 /auto、剧集区文件夹编号（tj_kv 的 auto:id / tv:id），下一次重新找 / 建
 *   · 论坛账号 / PikPak 账号层面的问题（stop，v7.2 论坛的带 forum: 1；或者 503 登录不上）：当成依赖出了问题，原地等 10 分钟，
 *     不烧规格、不算出错次数；这一轮后面排队的也不再去推
 *   · 整理（911）回 left > 0：还有垃圾文件没删完，r.d.org 先不记，下一轮再整理（一个规格最多 3 次，r.d.orgN），然后照常核对
 *   · 单个传输（911）：上一次 copy 暂时性失败、没拿到作业号（r.d.cretry）→ 这一次带 retry: 1，传输 Worker 按统计组认出
 *     上一次其实开了、还在跑的作业就接上（reused），不开第二个 rclone 作业
 *   · 改名作业跑完是失败、报原名找不到（directory not found），而新名字已经记下了 = 上一次其实挪完了（909 / 910 那条路
 *     作业丢了以后重发改名会这样）→ 用新名字往下走，不再重试 3 次判死（复查：只在上一个作业可能已经挪过时，见「v2.8 复查」）
 *   · 影片库 409 是按源排的闸门忙：这一轮后面同一个源排队的也照 Retry-After 一起等（c.memo.lbBusy），不再去排一次闸门
 *     （原因：影片库让推送在闸门前等 20 秒才回 409，一轮里第二条再去排就又是 20 秒，一轮的 22 秒就这么耗光了）
 *   · 剧集区要片库点头：原因 = 传输 Worker 会 sub 就把剧集放进 /auto/ram2，可线上的片库（Stream）比 v25.4 老、不扫 /auto/ram2，
 *     剧集传完了 App 里却一直看不到。改成片库也说它读的是同一个名字才放剧集区：片库 v25.4 起在 /api/auto/sync 的回包里带 tvSub
 *     （它读的剧集区，没开分层是 ''），老版本没有这个字段（很老的 404）→ 当 ''。每次真问到片库（streamSync）就记下它说的，
 *     存 tj_kv 的 st:sub = { sub, at }（没变不写，一次调用里只读一次）；推送时 sub = 传输 Worker 认得 sub 并且片库说的 === 这里的 tvSub，
 *     片库从来没问到过 = 不知道 → 照旧放 /auto（安全）。6 小时没人问过片库（或者从来没问过）：推剧集之前、一轮的最后顺手问一次
 *     （不带名字的 streamSync，只读；一次调用最多一次，熔断中、子请求预算不够就不问、用上一次的）。已经推了的照它记下的 r.d.sub 走，
 *     不挪；片库升级以后新推的剧集才进 /auto/ram2。面板「测试连接」和传输那一行写清楚片库认不认剧集区。
 *     复查四处：结果不明的那一次推送（pushTry）记下推到了哪个区（pushTry.sub），带 check 再推照它推，不重新决定（原因 = 影片库 v7.2
 *     只在同一个 parent 里找上一次的任务，片库说的中途变了就推到另一个区、找不到、建第二个云下载任务，头一个晾在老地方）；
 *     顺手问没问成（401 / 403 不抛错、不熔断，5xx、连不上）记 st:try、30 分钟里不再问（原因 = st:sub 一直是旧的，一分钟一轮每轮都去问）；
 *     一轮最后的顺手问和追踪一样只在 22 秒之内（原因 = 只读超时 30 秒，过了 22 秒再问会跑过下一分钟的定时任务）；
 *     片库说 '' 记下为什么（why：old 老版本 / off 关了 AUTO_FOLDER / flat 没开剧集区），面板照实写，不再一律写「老版本」
 * v2.8（给 App「全部影片」页用：一年一节，电影 / 剧集各一排）：
 *   · 新接口 GET /app/years：原因 = App 一年一个源各问一次 /app/catalog，7 年就是 14 个来回、每个都单独查一遍 D1 的请求进度。
 *     改成一次回齐：影片库的目录页并行去问（同时最多 6 个、一次最多 16 个子请求、最多等 20 秒），没问到的那一格是 { error: 1 }，
 *     请求进度一个源只查一次 D1（latestFor 多于 90 个改用 json_each 一个参数）；拼好的回包进 Cache API 5 分钟（key 带参数和这一个小时），
 *     弱 ETag，没变回 304（复查：影片库的目录页另外一格一份缓存，见「v2.8 复查」）
 *   · /app/catalog 带 year、没明说 min：原因 = 默认 min 6（评分 6 分以上、评分人数 50 以上）是首页的口径，一年的清单只剩一小撮，
 *     冷门的、刚上的整年看不到。改成按年份列时 min = 0（明说了 min 照旧）
 * v2.8 复查（审查结论六条；只改这个 Worker，接口、D1 的表不变，老 App、老版本的影片库 / 传输 Worker 照旧能跑）：
 *   · 推送回 2xx、回包却是空的 / 读到一半断了 / 半截 JSON：原因 = readJSON 把它变成 {}，拿 items[0] 就成了「这个规格推不了、未知原因」，
 *     烧掉规格、下一轮推下一个 —— 那边其实建成了的话就是第二个云下载任务，头一个没人管、一直往 /auto 里下。
 *     改成按 tid 找这一部的结果；回包里没有它（或者没写 ok）= 结果不明：记 pushTry、3 分钟后带 check 再推同一个规格。
 *     影片库明说 ok: 0、又不是 retry 才烧规格（影片库每一版都回 tid 和 ok，老版本照旧）
 *   · 推送回 503 + pk（影片库那边 PikPak 登录不上 / 要验证码 / 冷却中）：原因 = lb() 给 5xx 都标 net，先记了 pushTry 才去 pushHold，
 *     还算进影片库的熔断（10 分钟放一次试探、又是 503，几次就把影片库熔断了）；恢复以后每次推都带 check，影片库要先列一遍任务
 *     （又一个 PikPak 调用、至少 9 秒），闸门挤的时候更容易回「来不及，稍后再推」。v7.2 只在 pkPush 一开头登录那一下回 5xx + pk，任务还没建。
 *     改成 5xx 带 pk 不记 pushTry（pkSide）；503 + pk 不算熔断（e.acct，和 409 忙一样），列 / 建文件夹时碰上的也照 pushHold 原地等、
 *     这一轮后面的不再去问（advance）。没带 pk 的 5xx、超时、断线照旧记 pushTry
 *   · 改名「原名找不到就认新名字」：原因 = r.d.newname 在第一个作业开的时候就记下了，第一个作业就报找不到（原名本来就不在）也认，
 *     拿一个不存在的文件夹去加追踪码、传、核对，几个小时后报一个不相干的错，真的文件夹留在 PikPak 上（2.7 是 3 次后判死、原因写对的）。
 *     改成只在上一个作业可能已经挪过时才认（renameMayMoved：作业丢了 lost、卡住停掉了、跑完是别的失败 → r.d.rre）；重发当场回 404 那条路一样
 *   · /app/years 的请求进度：原因 = 用 for…in 拼编号，最早的一年在前，测试放的那一部排在第 24 个，cap 退回 90 也测不出来；真退回了
 *     砍掉的是今年、去年的。改成新的年份在前拼；测试两头各放一部，并核对绑进 json_each 的编号个数和顺序
 *   · /app/years 的缓存：原因 = 只缓存拼好的回包，key 带 per（1–40）、src、from / to，又不要口令，换一个参数就是一次落空、14–16 个
 *     影片库子请求（每个也在影片库的源闸门前排队，和推送抢；也算影片库每天的请求数）。改成影片库的目录页一格（源 + 年份）一份缓存
 *     （yearsCells：Cache API 一条，key 只带这一个小时和版本号），什么参数都共用，5 分钟里同一格只问一次（没问到的 30 秒）；
 *     年份只认今年往前 8 年到明年（再早 / 再晚的夹进来），5 分钟里影片库最多被问 20 次。拼好的回包照旧缓存（放到最早过期的那一格为止）。
 *     没有要求用户名头：App 问 /app/years 不带 x-cuven-user，要了它 App 就退回一年一年问 /app/catalog（14 个来回，更贵）
 *   · 推送带的 btih：影片库 v7.2 不看它（/api/pikpush 只取 tid、name、check，按自己记下的任务编号和重新从帖子里取的 info hash / 名字找），
 *     以前头注和 README 写成「按这边带的 btih 找」，改了说法；照样带上，不碍事（影片库那边要用得改影片库）
 *
 * v2.7：稳定性 / 性能（用户要求：加强请求添加流程里每个 Worker 的稳定性、性能）。只改这个 Worker，接口和 D1 的表都兼容 2.6
 *   · 清洗（电影文件夹）：原因 = 挑中的视频挪进 /auto 以后才记下 r.d.file，读回来 / 删原文件夹那一下被掐（预算、PikPak 抖了），
 *     下一轮去原文件夹里找 →「文件夹里没有视频」→ 换规格，挪出来的视频留在 /auto 没人管；删原文件夹失败（连预算用完）也被吞掉。
 *     改成挪之前先记下 r.d.file = 视频、r.d.junk = 原文件夹，后面照单个文件那条路走（可重入）；删原文件夹、drop() 删任务 / 文件
 *     遇到预算、熔断、暂时性错误都往上抛（下一轮再删），drop() 的「放弃」日志挪到删完以后（重试不重复记）
 *   · 有人跟上一部正在推进的：原因 = 跟上的那条 UPDATE 带 rev + 1，这一轮推进完的那条（已经挪了文件、开了传输）存不进去，
 *     下一轮重做一遍（换规格、开第二个 rclone 作业）。改成跟上不动 rev（只改 users / updated），定时任务存的时候也不写 users
 *   · 一轮的租约：原因 = 租约 55 秒、从不释放，一轮可以跑到 80 秒以上（一个传输调用最长 60 秒），下一分钟的定时任务拿到租约、
 *     同一条推进两次；面板「立即跑一轮」根本不拿租约。改成租约带主人、跑完就还（120 秒兜底），面板也要拿（拿不到回 busy）；
 *     一轮有截止时刻（95 秒）：时间不够一个完整调用的有副作用的调用（开传输、改名、推送、挪 / 删文件）这一轮不发，只读的调用缩短超时
 *   · flush()：原因 = 先清空写入缓冲再写 D1，那一批写失败了，这几条的进度（已经开的作业、挪过的文件）就丢了。改成写失败放回去、
 *     收尾时再写一次（rev 挡住已经写进去的那条）
 *   · 批量传输：传输 Worker 910 回 { jobid: 0, reused, running: 1 }（这一组在跑、作业号没找到）不再当出错（以前每 70 秒重问一次、
 *     一天后退回单个传输，和还在跑的批量作业一起传）：记成「传输中（作业号未知）」，5 分钟再接一次作业号
 *   · 批量进度只往前走：重开以后 rclone 新的一组从 0 算起，成员和 /app/flow 的进度会从 60% 跳回 5%；记下最大值（pmax）
 *   · D1 读的行数：/app/requests 每次把整张 tj_req 读一遍（json_each 挡住了索引）、libNudge 每轮读全部 done 的行。
 *     加索引 tj_req_stnext(stage, next)，/app/requests 改成进行中的 + 30 天内结束的两段（都走 stage 索引），面板也不再整张表排序
 *   · /app/requests 的 ETag：原因 = 每次存都把 updated 改成现在，等着的那几条（下载中、排队、等凑批、批量成员）几分钟一变。
 *     改成 App 看得到的（阶段、百分比、片名、批次）变了才动 updated
 *   · /app/flow 的实时进度：先盖戳再问（5 秒里别的人直接用上一份），超时 8 秒（以前 60 秒，App 跟着等）
 *   · 追踪（trackHomes）：原因 = 每次都挑最新的 40 条，还在 /auto 的不写，下一次又是这 40 条，更早的从来轮不到。改成按编号往后翻（游标）
 *   · 改名：传输 Worker 910 回 done: 1（上一次已经改完）不再当作业去问，直接往下走
 *
 * v2.6：请求中心批量提交、凑满一批一起传（用户要求：请求添加先放进请求中心，最多 50 部电影 / 剧集的一季，按「确认」一次提交；
 *       至少 16 部下完、清洗好了再一起传，16 路并行传输、16 路并发核对，效率最高；电影照旧在 /auto，剧集放进 /auto/ram2）
 *   · POST /app/requests/batch：一次提交整个请求篮，一组 SQL 做完（json_each），不一条一条问影片库（版本留给 ① 去问）；
 *     每条回 created / joined / failedRecently / limit / invalid。同一次提交的记同一个 bid
 *   · 新的一步 ready（等待凑批；App 上还是 STEP 4「等待传输」）：清洗 / 改名好的先在这儿加追踪码（同一个文件夹一轮只列一次），
 *     然后停着等，不用每轮都排上。凑够 16 部（面板里调）→ 一个 rclone 作业一起传（传输 Worker 的 /api/link/batch-copy，
 *     Transfers 16 / Checkers 16，作业的 key 是批次编号：开的时候超时了，下一轮再开也不会开出两个）。一次只跑一批，多的凑下一批
 *   · 凑不满也不干等：最早的一部等了 30 分钟（老版本 App 一部一部提交的 10 分钟）、前面没有还能清洗好的了、
 *     这一次提交的都清洗好了 → 有几部传几部。VPS 熔断中不开批；单个传输还在跑也先等它传完（rclone 内存）
 *   · 一批一个作业：每轮只问一次作业进度，成员的百分比一条 SQL 一起改；传完一次核对一批（batch-verify）、
 *     一次删 8 个 PikPak（batch-purge）+ 一次删云下载任务、一次问片库；对不上的等这一批传完再一个一个补传（原来那条路）
 *   · 剧集放进 /auto/ram2（面板里可改）：推送、按名字找、加追踪码都在那个文件夹里，传输 Worker 的每个调用都带 sub，
 *     发行检查把剧集的名字放在 tv 里一起问。传输 Worker 是老版本（909，ping 里没有 sub / batch）就照旧放 /auto、一个一个传，
 *     试列时发现 rclone 不认筛选规则（409 nofilter）也退回一个一个传
 *   · GET /app/flow：凑批进度和正在传的那一批（字节、速度、剩余时间、我的是哪几部），给请求中心的动画和进度条；带 ETag，
 *     只有汇总、不带别人的片名；正在传的时候问一次实时进度（缓存 5 秒，VPS 熔断中不问）
 *   · 批量里取消一部：这一批照常跑完，传完那一部不核对、不删，日志写清楚它传到 Dropbox 的那份留在原处
 *   · 一次只跑一批，库里也挡住：在 copy 的批次单独查（收尾中的批次再多也挤不掉正在传的那一批），开批的那条 INSERT 带
 *     NOT EXISTS（面板「推进一轮」不拿租约，撞上定时任务也开不出第二批）；库里万一已经有两批在 copy，后面那批的成员一直停着，
 *     前面那批传完、下一轮才开它的作业，这期间不凑新的一批、不开单个传输
 *   · 凑批、/app/flow 按 stage 查的走新索引 tj_req_stage（tj_req 不删旧的，以前每轮把整张表读两遍）；
 *     tick:last 多一项 over = 这一轮有几个子请求被预算挡回去（面板「系统」卡里写着）
 *   · 限额改大：每个用户 50（最多 100）、全部 200（最多 1000）；PikPak 同时云下载默认 16（凑得满 16 部）
 *   · 配合传输 Worker 910（sub / batch-copy / batch-verify / batch-purge）、Stream v25.4（认 /auto/ram2）
 *
 * v2.5：追踪码优先（用户要求：优先识别 auto 的唯一 TMDB 码，快速核对、正确添加影片和剧集）
 *   · 新请求先核对片库：片库里已经有带这个 TMDB 编号（剧集再加季）追踪码的那一部（以前的请求加的，在 /auto 或已经挪进
 *     ram / ram2），就不再下载，直接就绪「片库里已有」——问一次片库（/api/auto/sync?tmdb=m550 / tv1399s2），零 PikPak、零 VPS
 *   · 问不成（片库连不上、老版本）就照常下，不耽误
 *   · 配合 Stream v25.3（按 TMDB 编号找）、索引库 v7.1（追踪码直接判「库中已有」）
 *
 * v2.4：文件抵达 /auto 自动通过最终审核（用户要求：当文件抵达 auto 自动通过最终审核，使影片可以播放）
 *   · 两端核对一致、PikPak 那份删了 = 抵达 /auto：当场通过最终审核，App 上 100%、「立即播放」、「已就绪」通知；
 *     不再进「最终发行审批」等人，也不再像 2.2 那样等片库收录了才算（最多等 15 分钟）
 *   · 通过的同时请片库马上收录（/api/auto/sync）。片库还没收录的，之后每分钟催一次（前 15 次，之后每 30 分钟，最多一天），
 *     收录了就停；App 里按「立即播放」时也会再催片库一次
 *   · 以前停在「最终发行审批」的（升级之前进来的、片库那时还是老版本的）下一轮直接通过
 *   · 片库不收录 /auto（老版本 / 关了）照样通过，日志写清楚要等工作人员挪进片库才能播放
 *   · 控制面板「设置」里可以关掉（关了就照旧等工作人员发行）
 *
 * v2.3：名字里带追踪码，传完以后也能一直追踪（用户要求：在文件和文件夹名中带上 auto-TMDB唯一码-内部代码）
 *   · 开始传 Dropbox 之前，在 PikPak 上把电影文件 / 剧集文件夹改个名，带上追踪码：
 *       电影  Fight.Club.1999.1080p.[auto-m550-r13].mkv
 *       剧集  Game.of.Thrones.S02.1080p.[Full-4]-Cuven®.[auto-tv1399s2-r14]
 *     m / tv + TMDB 编号（电影和剧集的编号会重复，所以带类型；剧集再带季），最后是 r + 这条请求的编号（面板里的 #13；
 *     带个 r 是免得 2001 这种编号被当成年份）
 *   · 片库（Stream Worker v25.2）认得追踪码：直接按 TMDB 编号认片（不靠文件名猜），App 对得准
 *   · 问片库收录了没有时连追踪码一起问：在 /auto 里、已经被挪进 ram / ram2，都认得出来
 *   · 就绪以后接着追踪（30 分钟一轮，最多 30 天）：工作人员挪去哪儿了，面板和日志里写清楚；
 *     找了 3 小时都找不到（改了名、删了）才停
 *   · App 里「继续观看」和片单也按追踪码跟着走：工作人员挪了位置，进度不丢
 *   · 控制面板「设置」里可以关掉（关了就照原名传）；改名失败（没填 PikPak、找不到、PikPak 拒绝）就照原名传，不耽误
 *
 * v2.2：传到 Dropbox 的 /auto 就立即可用（用户要求：在 auto 文件夹时就立即可用）
 *   · 两端核对一致、删掉 PikPak 那份以后，请片库（Stream Worker v25.1 起的 /api/auto/sync）马上重看一眼 /auto；
 *     片库回「收录了」就直接算就绪：App 上 100%、按钮变「立即播放」、发「已就绪」通知，不再等工作人员挪进 ram / ram2
 *   · 片库还没收录（Dropbox 的列表慢几秒）：每分钟再问，15 分钟还不行就转去「最终发行审批」照旧等；那期间片库收录了一样算就绪
 *   · 片库是老版本（没有这个接口）或关了 AUTO_FOLDER：照旧等工作人员发行，什么都不坏
 *   · 一轮里要问的一次问完（?item=…&item=…）；控制面板「设置」里可以关掉（关了就是 v2.1 的样子）
 *
 * v2.1：修「经常两端核对不一致、重新传输」
 *   · 列目录失败 = 没核对成（暂时性错误，过会儿再核对），不再当「不一致」整个重传
 *   · 传完等 45 秒再核对；第一次不一致隔 2 分钟再核对一次，还不一致才补传
 *   · 补传只传缺的 / 大小不对的；第二次起改从 PikPak 原生接口拿、只按大小判断；补传 3 次还不行才停下，写清楚缺了哪些
 *   · 配合传输 Worker 909：逐个文件核对（源头用原生 pikpak 后端，NFC + 不分大小写，系统 / 临时文件不算，Dropbox 多出来的不算）
 *
 * v2.0：核心重做——稳、省、不堵
 *   · 熔断：影片库 / VPS / PikPak / TMDB 各自记健康，连续 3 次暂时性失败就熔断 2→4→8→15 分钟，要用它的请求原地等，
 *     不算出错、不换规格；到期放一次试探，通了就恢复（面板「系统」里看得到）
 *   · 智能队列：先把开了头的做完（发行检查 > 删除 > 核对 > 传输 > 改名 / 清洗 > 云下载 > 排队），排队中的每个人的第一个先上，
 *     好几个人在等的优先；PikPak 同时云下载、VPS 同时传输各有资源位（面板里调），满了排队，不会把 rclone 压垮
 *   · 批量：一轮里要问的 rclone 作业一次问完（/api/link/jobs），发行检查列一次目录（/api/link/exists {items}）
 *   · 看门狗：传输一小时 / 改名半小时没有新字节就停掉重开（copy 跳过已传完的）；VPS 重启丢了作业就从断点重开；
 *     依赖一天都连不上才停下等人
 *   · 状态只许按流程走（FLOW），每一步可重入；一轮的写入（请求 + 日志）攒起来一个事务写进 D1
 *   · /app/requests 带 ETag，App 轮询没变化时回 304
 *   要配合传输 Worker 908（52x 自动重试、批量接口）；老版本也能跑，只是退回一个一个问。
 *
 * v1.2：App 上的五步改成 等待制片商 → 等待回应 → 等待品质管理 → 等待传输 → 最终发行审批；给 App 的进度不再带内部说明
 *       （note / 规格 / 试过几个），只有控制面板看得到。
 * v1.1：D1 的表名都带 tj_ 前缀（tj_req / tj_kv / tj_log）。库和别的 Worker 共用、里面已经有叫 kv 的表时，
 *       v1.0 报 no such column: exp。建表后再对一遍列，缺的补上。
 *
 * App 里点「请求添加」→ 这里排队 → 每分钟的定时任务一步一步往前推：
 *
 *   ① 已请求    queued    问影片库（lb.cuven.us）这部片 / 这一季按规格排好的全部版本，取没试过的第一个，
 *                         让影片库把它推进 PikPak 的 /auto（影片库用它自己配的 PikPak 账号建云下载任务）
 *   ② 待传输    download  盯 PikPak 云下载任务到 100%。出错 / 2 小时没进度 / 12 小时没下完 → 删掉任务和文件，回到 ①
 *                         推下一个规格
 *   ③ 预处理中  clean     电影：文件夹里体积最大的视频移到 /auto，原文件夹进回收站（单文件直接用）
 *               check     剧集：传输 Worker 整理文件夹（删广告垃圾）→ 核对整季是否完整（总集数取标题里写的，
 *                         没写就按 TMDB 已播出的集数）→ 不完整 → 回到 ① 降档重试
 *               rename    剧集：传输 Worker 按发行命名改文件夹名（等 rclone 的任务跑完）
 *                         （2.6 起剧集推进、整理、改名都在 /auto/ram2 里，传 Dropbox 也传到 dropbox:auto/ram2）
 *   ④ 正在传输  ready     （2.6）加上追踪码，等凑够一批（默认 16 部）一起传；关了批量传输就直接 copy
 *                         （2.9 智能凑批：所有人加起来凑不满 16 部时，按这会儿能凑到的几部开，最晚还是等满 30 分钟）
 *               copy      VPS 上的 rclone：webdav:auto/<名字> → dropbox:auto/<名字>（先 copy；2.6 起一批一个作业）
 *               verify    两端核对（文件数 + 字节数），对不上重新 copy（最多 3 次）
 *               purge     核对一致才删 PikPak 那份
 *               （v2.4）删完 = 文件抵达 /auto：自动通过最终审核 → 完成（同时请片库收录，没收录的接着催）
 *   ⑤ 等待工作人员的最终发行  release  只有面板里关了「自动通过」才到这一步：每 5 分钟看一眼 dropbox:auto/<名字> 还在不在
 *                         （人工挪去 ram / ram2 之后就不在了）
 *   完成        done      可以播放了（在 /auto 里，或者已经发行）
 *
 * App 轮询 /app/requests 显示进度（STEP X OF 5、百分比），状态一变就发本地通知。
 *
 * 绑定 / 变量（Cloudflare 面板 → Worker → 设置）：
 *   DB             D1 数据库（表自己建，不用跑迁移；表名带 tj_ 前缀，可以和别的 Worker 共用一个库）
 *   ADMIN_KEY      控制面板口令（密钥）。PikPak 密码用它派生的密钥加密后存进 D1，换口令要重新填一次 PikPak 密码
 *   LB_GATE        影片库 Worker 的 GATE 口令（密钥）
 *   LINK_KEY       传输 Worker 的 LINK_KEY（密钥）
 *   LB_BASE        默认 https://lb.cuven.us
 *   TRANSFER_BASE  默认 https://transfer.cuven.us
 *   STREAM_BASE    默认 https://stream.cuven.online（TMDB 分季集数；v2.2 起也用它的 /api/auto/sync 让片库收录 /auto）
 *   STREAM_SYNC_KEY  可选（密钥）：Stream Worker 配了 AUTO_SYNC_KEY 时填同一个
 *   ACCOUNT_BASE   默认 https://check.cuven.us（老账户的用户名核对：请求要带真实存在的用户名）
 *   SECURITY_BASE  默认 https://security.cuven.us（新账户的账户编号核对：App 带 u_… 编号）
 *   AUTO_DIR       默认 auto
 *   定时触发器      * * * * *（每分钟）
 * PikPak 账号和密码在控制面板（https://tj.cuven.us/）里填：清洗（盯任务、移动、删文件夹）用它。
 * 它必须和影片库 Worker 配的 PIKPAK_USER 是同一个账号 —— 影片库推进哪个网盘，这里就去哪个网盘清洗。
 *
 * App 接口（不需要口令；请求类的要带 x-cuven-user: <用户名>）：
 *   GET  /app/catalog?src=movie|tv|all&q=&page=&sort=new|vote|hot|spec&own=all|hide&min=&year=
 *        索引里的全部已知影片 / 剧集（TMDB 编号），带上这部片的请求进度
 *   GET  /app/detail?src=movie|tv&id=<TMDB>&season=
 *        有没有可请求的资源（几个版本、最好的规格），这部 / 每一季的请求进度
 *   GET  /app/requests                 我的请求（进行中的 + 30 天内结束的）
 *   POST /app/requests { src, id, season }   请求添加（同一部 / 同一季已经有人在请求就跟上，不重复下）
 *   POST /app/requests/batch { items: [{ src, id, season, title?, year?, poster? }] }   （2.6）请求中心一次提交（最多 50 条）
 *   GET  /app/flow                     （2.6）凑批进度和正在传的那一批（请求中心的动画和进度条）
 *                                      （2.9：gate.need = 有效的凑批数，多 full / launchBy 预计开批 / why）
 *   GET  /app/years?src=movie|tv|all&from=&to=&per=
 *        （2.8）App「全部影片」：每一年、电影 / 剧集各一份目录第一页（片库里没有的、全部评分），一次回齐；带 ETag，5 分钟缓存
 *
 * 控制面板接口（x-admin-key: ADMIN_KEY）：/admin/api/state · cfg · pk · links · req · add · tick
 */

const VER = 'tj 3.5.2';
const MIN = 60000, HOUR = 3600000, DAY = 86400000;
const LIMIT = {
  userActive: 50,         // 一个用户同时进行中的请求（2.6：请求中心一次能提交 50 部）
  globalActive: 200,      // 全部进行中的请求
  perTick: 24,            // 一轮最多推进几条（轮询类的步骤批量问，便宜）
  tickMs: 22000,          // 一轮的时间预算（过了就不再开始推进新的一条）
  tickEnd: 95000,         // 一轮的截止时刻（2.7）：过了这个点不再发外部调用；有副作用的调用要剩得下一个完整的超时才发
  tickLease: 120000,      // 一轮的租约（2.7）：跑完就还，这个只是 Worker 被掐死、没来得及还的兜底（比截止时刻长）
  minCall: 5000,          // 只读的调用最少要剩这么久（2.7）
  fetches: 42,            // 一轮的子请求预算（免费计划 50）
  dlStall: 2 * HOUR,      // 云下载这么久没进度就换规格
  dlZero: 1 * HOUR,       // [3.0.1] 从开始就一直 0%（死种居多）：这么久就换规格，不用等满 dlStall
  dlMax: 12 * HOUR,       // 云下载最长等多久
  busyMax: 30 * MIN,      // 剧集文件夹里一直有没下完的分段文件
  copyTries: 3,           // 传输作业失败 / 卡住最多重来几次
  recopyMax: 3,           // 核对不一致最多补传几次
  verifySettle: 45000,    // 传完等这么久再核对（两边的目录列表刷新一下）
  verifyRecheck: 2 * MIN, // 第一次核对不一致：隔这么久再核对一次，还不一致才补传
  copyStall: HOUR,        // 传输这么久没有新字节：停掉重开
  renameStall: 30 * MIN,  // 改名这么久没有进展：停掉重来
  lostMax: 5,             // rclone 作业丢了（VPS 重启）最多重开几次
  depGiveUp: DAY,         // 依赖一直连不上多久就停下等人
  stepErrors: 20,         // 同一步连续出错这么多次就停下来等人看
  releasePoll: 5 * MIN,
  autoPoll: MIN,          // 自动通过最终审核以后片库还没收录：隔多久催一次
  trackEvery: 30 * MIN,   // 就绪以后追踪追踪码：多久看一次
  trackDays: 30 * DAY,    // 最多追多久
  trackLost: 6,           // 连着这么多次哪儿都找不到（改了名 / 删了）就不追了
  refail: DAY,            // 失败后多久用户可以重新请求
  /* 批量（2.6） */
  basketMax: 50,          // 请求中心一次最多提交几条
  batchMax: 16,           // 一批最多几部（rclone 一个作业）
  readyPark: 10 * MIN,    // 等待凑批的：多久自己醒一次（平时凑批那一步一起挑，不用每轮都排上）
  memberPark: 15 * MIN,   // 批量传输里的成员：进度由批次一起改，不用每轮都排上
  stuck: 10 * MIN,        // 前面的（下载 / 清洗中）退避这么久以上 = 一时半会儿清洗不好，凑批不等它
  oldWait: 10 * MIN,      // 老版本 App 一部一部提交的（bid = 0）最多等多久凑批
  capsEvery: 30 * MIN,    // 多久重新问一次传输 Worker 会什么（ping 的 caps）
  flowLive: 5000,         // /app/flow 的实时作业进度缓存多久
  flowLiveMs: 8000,       // /app/flow 问实时进度最多等多久（2.7；以前跟着传输调用的 60 秒，App 的请求也跟着挂着）
  jobless: 5 * MIN,       // 批量作业在跑、作业号没找到（910 的 running: 1）：多久再接一次作业号（2.7）
  trackBatch: 40,         // 追踪一轮最多问几条（2.7 起按编号往后翻）
  /* 2.8 */
  lbMs: 40000,            // 等影片库最多多久
  pushDeadline: 34000,    // 推送的 deadlineMs（影片库 v7.2：8–50 秒）：比 lbMs 短，影片库到点就回「稍后再推」，不会那边建成了、这边超时
  lbBusyMax: 2 * MIN,     // 影片库 409（源闸门忙）照 Retry-After 再来，最多等这么久
  pushHold: 10 * MIN,     // 论坛账号 / PikPak 账号层面的问题（stop / 503）：原地等这么久再推
  orgMax: 3,              // 整理回 left > 0（911）：一个规格最多整理几次
  stSubEvery: 6 * HOUR,   // 片库认的剧集区（st:sub）：这么久没人问过片库就顺手问一次；没变的时候也最多这么久才写一次 at
  stTryEvery: 30 * MIN,   // 顺手问片库没问成（401 / 403、5xx、连不上，st:try）：这么久里不再顺手问
  yearsDef: 7,            // /app/years 默认几年（到今年为止）
  yearsMax: 8,            // /app/years 最多几年
  yearsPer: 24,           // /app/years 每一格默认几部
  yearsPerMax: 40,        // /app/years 每一格最多几部（影片库一页 42 部）
  yearsMs: 20000,         // /app/years 问影片库最多等多久
  yearsCache: 300,        // /app/years 拼好的回包在 Cache API 里放几秒
  yearsCachePartial: 30,  // 有格子没问到的只放这么久
  /* 2.9 智能凑批 */
  soonGap: 2 * MIN,       // 只有 1 部、预计这么久里还有一部清洗好：先不开（一部一批开出去，下一部就要等它传完），最多等到最晚开批
  arriveWin: 2 * HOUR,    // 新请求的来速：看最近这么久里来了几次提交
  arriveRows: 64,         // 来速最多看最新的这么多行（按编号倒着取，不读整张表；来得很密时按这几行跨了多久算）
  arriveLead: 10 * MIN,   // 一部新请求从提交到清洗好、加好追踪码最少要这么久：离最晚开批不到这么久才来的赶不上（2.9 复查：还在排队的也按这个算）
  gateFresh: 5 * MIN,     // App / 面板用定时任务记下的凑批计划（tick:last 的 gate）：比这个旧 = 定时任务没在跑，照 2.8 给
  /* 2.9 复查 */
  dlQuiet: 10 * MIN,      // 云下载这么久没有进度（还是 0% 的从开始下载算）= 停住了，凑批不等它（换规格照旧是 dlStall 的 2 小时）
  smartGain: 5 * MIN,     // 离最晚开批不到这么久：早开省不了几分钟，预计只晚这么久以内的也算赶得上（最晚开批照样开）
  soloHold: 4 * MIN,      // 只有 1 部、等「马上清洗好」的那一部：最多等到它进等待凑批以后这么久（下一轮加追踪码 + soonGap + 一轮的误差）
  arriveBurst: 10 * MIN,  // 来速：一个人一部一部提交的（bid = 0）这么久之内算一次提交
  /* 3.0 自愈 */
  parkMax: 2,             // 能自己好的失败（VPS 反复重启、传输卡住 / 出错）先自己再来几次，用完了才失败
  parkWait: 30 * MIN,     // 第一次等这么久，之后翻倍
  mmMax: 8,               // rclone 的 pikpak: 远端看不到、PikPak 接口看得到（账号不一致）：原地等几次（5、10、20、30、30… 分钟，约 3 小时）
  missMax: 4,             // 传输说文件夹找不到：同一个规格最多纠正几次（改名字、挪回去、等列表同步），还不行换规格
  missDrops: 2,           // 因为「文件夹找不到」换掉几个规格以后就不再换（是系统问题，不是资源问题）：判失败 dir_missing
  badTidAge: 7 * DAY,     // 没有种子附件 / 磁力链接的帖子：记多久（这期间所有请求都跳过它）
  badTidMax: 3000,        // 最多记几个
  failedDays: 14,         // /admin/api/failed 默认看几天
  failedMax: 1000,        // /admin/api/failed 最多回几条
  reqBatch: 100,          // POST /admin/api/req 批量一次最多几条
  /* 3.1 共用并行预算 */
  liveFresh: 3 * MIN,     // 批量的实时进度（b.d.live）多新才信它「还剩几个文件在传」
  relayFree: 8,           // 一批收尾时空出这么多路以上，下一批接着开（接力）
  maxRuns: 2,             // 同时在 copy 的批量最多几批
  dirCost: 4,             // 单个传输一个文件夹占几路（传输 914 起目录收 transfers；老版本也按 4 算，偏保守）
  /* 3.3.3 */
  listSettle: 5 * MIN,    // 批量作业开了这么久 = 列完了（rclone 一边列一边排队，列完以前 totalTransfers 偏小；开批前传输已经试列过一遍，列得很快）
  tailFiles: 2,           // 拖尾：作业里只剩这么多个以内的文件
  tailEta: 6 * HOUR,      // 拖尾：按这会儿的速度还要这么久以上
  tailWait: 30 * MIN,     // 拖尾：连着这么久都这样才拆
  pkProbeGap: 30 * MIN,   // PikPak 要人机验证：上一次被拦以后这么久内，走原生接口的补传都不开
  nativeStall: 15 * MIN,  // 3.3.5：PikPak 要人机验证时，走原生接口的补传这么久一个字节都没有就停掉
  /* 3.3.11 PikPak 给文件限速：单个传输开了 crawlFor，平均和这会儿都不到 crawlSpeed（字节 / 秒）、照这样还要 crawlEta 以上
     → 停掉，歇 crawlRest（翻倍，最多 crawlRestMax）再换另一个来源传 */
  crawlFor: 30 * MIN,
  crawlSpeed: 512 * 1024,
  crawlEta: 12 * HOUR,
  crawlRest: 4 * HOUR,
  crawlRestMax: 24 * HOUR,
  /* 3.2 多个 Dropbox */
  spaceEvery: 10 * MIN,   // 多久问一次各 Dropbox 剩多少（/api/link/about）
  spaceMargin: 20 * 1073741824,   // 挑目标时多留这么多（另外再乘 1.1）
  /* 3.4 */
  extGap: [30 * MIN, HOUR, 2 * HOUR, 4 * HOUR, 6 * HOUR],   // 外部限制（流量用完、Dropbox 满、授权出错）：隔多久再探 / 再试，由短到长
  trafficPark: 30 * MIN,  // 等流量恢复的：多久自己醒一次（恢复的那一刻会一起叫醒）
  trafficAgain: 2 * HOUR, // 探着好了、这么久以内又报用完：当没好过，间隔接着往上数
  quotaEvery: HOUR,       // 多久问一次 PikPak 的流量额度
  pkSpaceEvery: 30 * MIN, // 多久问一次 PikPak 剩多少空间（剩得不多、流量用完时 10 分钟）
  pkReserve: 50 * 1073741824,     // 推送时给 PikPak 留多少（最多总量的 3%）
  spaceGrew: 10 * 1073741824,     // 报过满的 Dropbox：剩余比那时候多出这么多 = 真的腾出来了
  stageMax: 14 * DAY, trafficMax: 35 * DAY,      // 3.5 同一步最多待多久
  revDays: 45, revTotal: 12, goneMax: 2, libDays: 14 * DAY, holdHours: 24, keepBatches: 500,
  authGiveUp: 7 * DAY,    // Dropbox 授权出错最多等多久
  burnMax: 3,             // 同一部从 PikPak 读的字节超过它大小的几倍就先歇着
  burnRest: DAY,          // 3.4.1：等这么久再试一次（或者人点）
  relProof: 100 * 1048576, relFew: 5, relNudge: 15 * MIN,      // 3.4.3 分批放行
  srcSee: 10 * MIN, srcSlow: 512 * 1024, srcFast: 2 * 1048576, srcTry: DAY,      // 3.5.2 来源变慢：看多久、每个文件多慢算慢、多快算快、多久试一次
  slowFor: 30 * MIN, slowSpeed: 2 * 1048576, slowEta: 3 * HOUR,      // 3.4.1 批量太慢
  revEvery: 2 * MIN, revPer: 2, revMax: 3,   // 误判失败的放回去：隔多久一次、一次几条、每条最多几次
};
const ACTIVE = ['queued', 'download', 'clean', 'check', 'rename', 'ready', 'copy', 'verify', 'purge', 'release'];
const ENDED = ['done', 'failed', 'cancelled'];
/** 按 stage 查的 SQL 片段（2.7）：写成 stage IN (…)（常量，不占绑定参数）才走得上 stage 的索引；
    stage NOT IN (…) 用不上索引，整张表读一遍（tj_req 不删旧的）。CAPPED = 算进限额的（等发行的不算）。
    每轮 / App 每次轮询都跑的几条还写了 INDEXED BY：库里有了统计（有人跑过 PRAGMA optimize / ANALYZE）以后，SQLite 只知道
    stage 平均每个值几行、不知道进行中的只占一小撮，会改走 tj_req_next（next <= 现在：全部历史的 next 都是 0）或者整张表扫一遍 */
const inList = (xs) => 'stage IN (' + xs.map(s => "'" + s + "'").join(',') + ')';
const ACTIVE_SQL = inList(ACTIVE), ENDED_SQL = inList(ENDED), CAPPED_SQL = inList(ACTIVE.filter(s => s !== 'release'));
/** 还在下载 / 清洗的（凑批时「前面还有没有能清洗好的」） */
const UPSTREAM = ['queued', 'download', 'clean', 'check', 'rename'];
const STEP_OF = { queued: 1, download: 2, clean: 3, check: 3, rename: 3, ready: 4, copy: 4, verify: 4, purge: 4, release: 5, done: 5 };
/* App 上给用户看的五步（用户定的说法）。内部在做什么（推到 PikPak、清洗、传 Dropbox…）只在控制面板里看得到 */
const STEP_LABELS = ['等待制片商', '等待回应', '等待品质管理', '等待传输', '最终发行审批'];
const STAGE_TEXT = {
  queued: '排队，准备推送到 PikPak', download: 'PikPak 云下载中', clean: '清洗文件夹', check: '整理并核对整季',
  rename: '按发行命名', ready: '等待凑批传输', copy: '传输到 Dropbox', verify: '核对两端', purge: '清理 PikPak', release: '等待工作人员发行',
  done: '已发行', failed: '失败', cancelled: '已取消',
};
const VIDEO_RE = /\.(mkv|mp4|m4v|ts|m2ts|mts|avi|mov|wmv|flv|webm|rmvb|iso)$/i;
const SAMPLE_RE = /(^|[.\s_\-\[(])(sample|trailer|预告|花絮)([.\s_\-\])]|$)/i;

const base = (env, k, d) => String(env[k] || d).replace(/\/+$/, '');
const now = () => Date.now();
const clamp = (v, a, b) => Math.min(b, Math.max(a, v));
const json = (o, status = 200, h = {}) => new Response(JSON.stringify(o), {
  status, headers: { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store', ...h } });
const err = (msg, extra) => Object.assign(new Error(msg), extra || {});
const sleep = (ms) => new Promise(r => setTimeout(r, ms));

/* ══════════════════════════════════════════════════════════════════
   D1
   ══════════════════════════════════════════════════════════════════ */
/* 表名都带 tj_ 前缀：D1 库可能和别的 Worker 共用，里面已经有 kv / log / req 这种常见名字的表
   （用户实测：库里原来就有一张没有 exp 列的 kv，CREATE TABLE IF NOT EXISTS 跳过了它，查询报 no such column: exp）。
   建表之后再对一遍列：缺的列补上（以后加列也走这里），不碰别人的表。 */
const SCHEMA = [
  `CREATE TABLE IF NOT EXISTS tj_req (
     id INTEGER PRIMARY KEY AUTOINCREMENT, src TEXT NOT NULL, tmdb INTEGER NOT NULL, season INTEGER NOT NULL DEFAULT 0,
     title TEXT, year TEXT, poster TEXT, users TEXT NOT NULL DEFAULT '[]', stage TEXT NOT NULL, pct REAL NOT NULL DEFAULT 0,
     note TEXT, data TEXT NOT NULL DEFAULT '{}', created INTEGER, updated INTEGER, since INTEGER,
     next INTEGER NOT NULL DEFAULT 0, rev INTEGER NOT NULL DEFAULT 0, bid INTEGER NOT NULL DEFAULT 0, bat INTEGER NOT NULL DEFAULT 0)`,
  `CREATE TABLE IF NOT EXISTS tj_kv (k TEXT PRIMARY KEY, v TEXT, exp INTEGER NOT NULL DEFAULT 0)`,
  `CREATE TABLE IF NOT EXISTS tj_log (id INTEGER PRIMARY KEY AUTOINCREMENT, rid INTEGER, at INTEGER, msg TEXT)`,
  /* 2.6 批量传输：一批一行。items = 成员（rid、名字、类型、sub），data = 作业号、进度、看门狗；ended > 0 = 收尾了 */
  `CREATE TABLE IF NOT EXISTS tj_batch (id INTEGER PRIMARY KEY AUTOINCREMENT, stage TEXT NOT NULL DEFAULT 'copy',
     items TEXT NOT NULL DEFAULT '[]', data TEXT NOT NULL DEFAULT '{}', created INTEGER, updated INTEGER,
     ended INTEGER NOT NULL DEFAULT 0, rev INTEGER NOT NULL DEFAULT 0)`,
  /* 3.3 落在备用空间里的（核对一致的那一刻记下；merged = 点了「人工合并完成」的时刻，0 = 还没合并）。
     单独一张表：定时任务写回请求那一行时不会把它盖掉；找「没合并的」走索引，不用把 tj_req 的历史整张读一遍 */
  `CREATE TABLE IF NOT EXISTS tj_spare (rid INTEGER PRIMARY KEY, dst TEXT NOT NULL, at INTEGER NOT NULL, merged INTEGER NOT NULL DEFAULT 0)`,
];
/** 每张表应该有的列（补列用：ALTER TABLE ADD COLUMN 加不了主键，主键列只能建表时有） */
const COLUMNS = {
  tj_req: [['src', "TEXT NOT NULL DEFAULT ''"], ['tmdb', 'INTEGER NOT NULL DEFAULT 0'], ['season', 'INTEGER NOT NULL DEFAULT 0'],
           ['title', 'TEXT'], ['year', 'TEXT'], ['poster', 'TEXT'], ['users', "TEXT NOT NULL DEFAULT '[]'"],
           ['stage', "TEXT NOT NULL DEFAULT 'queued'"], ['pct', 'REAL NOT NULL DEFAULT 0'], ['note', 'TEXT'],
           ['data', "TEXT NOT NULL DEFAULT '{}'"], ['created', 'INTEGER'], ['updated', 'INTEGER'], ['since', 'INTEGER'],
           ['next', 'INTEGER NOT NULL DEFAULT 0'], ['rev', 'INTEGER NOT NULL DEFAULT 0'],
           /* 2.6：bid = 请求中心同一次提交的（0 = 老版本 App 一部一部提交的），bat = 在哪一批批量传输里 */
           ['bid', 'INTEGER NOT NULL DEFAULT 0'], ['bat', 'INTEGER NOT NULL DEFAULT 0']],
  tj_kv: [['v', 'TEXT'], ['exp', 'INTEGER NOT NULL DEFAULT 0']],
  tj_log: [['rid', 'INTEGER'], ['at', 'INTEGER'], ['msg', 'TEXT']],
  tj_batch: [['stage', "TEXT NOT NULL DEFAULT 'copy'"], ['items', "TEXT NOT NULL DEFAULT '[]'"], ['data', "TEXT NOT NULL DEFAULT '{}'"],
             ['created', 'INTEGER'], ['updated', 'INTEGER'], ['ended', 'INTEGER NOT NULL DEFAULT 0'], ['rev', 'INTEGER NOT NULL DEFAULT 0']],
};
const INDEXES = [
  `CREATE UNIQUE INDEX IF NOT EXISTS tj_req_live ON tj_req(src, tmdb, season) WHERE stage NOT IN ('done','failed','cancelled')`,
  `CREATE INDEX IF NOT EXISTS tj_req_next ON tj_req(next)`,
  `CREATE INDEX IF NOT EXISTS tj_req_tmdb ON tj_req(tmdb)`,
  `CREATE INDEX IF NOT EXISTS tj_req_bat ON tj_req(bat)`,
  `CREATE INDEX IF NOT EXISTS tj_batch_open ON tj_batch(ended)`,
  /* 2.6：凑批每轮按 stage 查（等待凑批的、前面还在下载 / 清洗的、排队的单个传输），/app/flow 每 5 秒也查；
     tj_req 不删旧的（就绪 / 失败的留着追踪、看历史），没有这个索引每次都把整张表读一遍（D1 按读了几行算） */
  `CREATE INDEX IF NOT EXISTS tj_req_stage ON tj_req(stage, since)`,
  /* 2.7：每轮挑到期的（stage IN … AND next <= ?）、libNudge（done 的 next > 0）按 stage + next 直接找到那几行；
     以前 libNudge 走 tj_req_stage，每轮把全部 done 的行读一遍 */
  `CREATE INDEX IF NOT EXISTS tj_req_stnext ON tj_req(stage, next)`,
  `CREATE INDEX IF NOT EXISTS tj_spare_open ON tj_spare(merged)`,
];
let SCHEMA_OK = false;
async function db(env){
  if (!env.DB) throw err('没绑 D1：Worker 设置 → 绑定 → D1 数据库，变量名 DB', { conf: 1 });
  if (SCHEMA_OK) return env.DB;
  await env.DB.batch(SCHEMA.map(s => env.DB.prepare(s)));
  const add = [];
  for (const [table, cols] of Object.entries(COLUMNS)){
    const have = new Set(((await env.DB.prepare('PRAGMA table_info(' + table + ')').all()).results || []).map(c => c.name));
    for (const [name, type] of cols) if (!have.has(name)) add.push('ALTER TABLE ' + table + ' ADD COLUMN ' + name + ' ' + type);
  }
  if (add.length) await env.DB.batch(add.map(s => env.DB.prepare(s)));
  await env.DB.batch(INDEXES.map(s => env.DB.prepare(s)));
  SCHEMA_OK = true;
  return env.DB;
}
async function kvGet(env, k){
  const r = await (await db(env)).prepare('SELECT v, exp FROM tj_kv WHERE k = ?').bind(k).first();
  if (!r || (r.exp && r.exp < now())) return null;
  try { return JSON.parse(r.v); } catch { return null; }
}
async function kvPut(env, k, v, ttl){
  await (await db(env)).prepare('INSERT INTO tj_kv (k, v, exp) VALUES (?, ?, ?) ON CONFLICT(k) DO UPDATE SET v = excluded.v, exp = excluded.exp')
    .bind(k, JSON.stringify(v), ttl ? now() + ttl : 0).run();
}
async function kvDel(env, k){ await (await db(env)).prepare('DELETE FROM tj_kv WHERE k = ?').bind(k).run(); }
/** 一轮只跑一个：定时任务和面板上的「立即跑一轮」撞上时后来的直接走。
    owner（2.7）= 这一轮的令牌：跑完用它还（unlease），别人的租约还不掉 */
async function lease(env, k, ms, owner){
  const t = now();
  const r = await (await db(env)).prepare(
    'INSERT INTO tj_kv (k, v, exp) VALUES (?, ?, ?) ON CONFLICT(k) DO UPDATE SET v = excluded.v, exp = excluded.exp WHERE tj_kv.exp < ?')
    .bind(k, owner || '1', t + ms, t).run();
  return !!(r.meta && r.meta.changes);
}
/** 还租约（2.7）：exp = 0 比现在早，下一个马上拿得到；只还自己的（v = 这一轮的令牌） */
async function unlease(env, k, owner){
  await (await db(env)).prepare('UPDATE tj_kv SET exp = 0 WHERE k = ? AND v = ?').bind(k, owner).run();
}
async function logMsg(env, rid, msg){
  try { await (await db(env)).prepare('INSERT INTO tj_log (rid, at, msg) VALUES (?, ?, ?)').bind(rid || 0, now(), String(msg).slice(0, 500)).run(); } catch {}
}

function rowOf(x){
  if (!x) return null;
  let d = {}, users = [];
  try { d = JSON.parse(x.data || '{}') || {}; } catch {}
  try { users = JSON.parse(x.users || '[]') || []; } catch {}
  return { ...x, d, users };
}
async function getReq(env, id){
  return rowOf(await (await db(env)).prepare('SELECT * FROM tj_req WHERE id = ?').bind(id).first());
}
/** 存一条：rev 对得上才写（面板上刚取消 / 重试过的，这一轮推进的结果作废）。
    不写 users（2.7）：跟上的人只由跟上的那条 UPDATE 加（它不动 rev），这里写的话会拿读进来时的旧名单把刚跟上的人盖掉 */
async function saveReq(env, r){
  const t = now();
  const res = await (await db(env)).prepare(
    `UPDATE tj_req SET title = ?, year = ?, poster = ?, stage = ?, pct = ?, note = ?, data = ?, updated = ?, since = ?,
       next = ?, bat = ?, rev = rev + 1 WHERE id = ? AND rev = ?`)
    .bind(r.title || '', r.year || '', r.poster || '', r.stage, +r.pct || 0, r.note || '',
          JSON.stringify(r.d || {}), t, r.since || t, r.next || 0, r.bat || 0, r.id, r.rev).run();
  const ok = !!(res.meta && res.meta.changes);
  if (ok){ r.rev++; r.updated = t; }
  return ok;
}

/* ══════════════════════════════════════════════════════════════════
   设置（PikPak 密码加密存放）
   ══════════════════════════════════════════════════════════════════ */
const CFG_DEF = { pkUser: '', pkPass: '', tpl: 'rel', lang: 'en', grp: 'Cuven®', userCap: LIMIT.userActive,
                  globalCap: LIMIT.globalActive, paused: false,
                  pkSlots: 16,    // PikPak 同时云下载几个（2.6：16 个，凑得满一批）
                  vpsSlots: 2,    // VPS 同时传输几个（rclone 一次跑太多会把内存吃满、整个进程被杀；批量传输在跑时单个的一律等）
                  autoReady: true,    // 文件抵达 /auto 自动通过最终审核（不等工作人员发行）
                  tagNames: true,     // 名字里带追踪码 [auto-m550-r13]（传完以后也能一直追踪）
                  /* 批量（2.6） */
                  batch: true,        // 清洗好的凑够一批一起传（关了就是一部一部传）
                  batchMin: 16,       // 凑够几部开一批
                  batchMax: 16,       // 一批最多几部
                  batchWait: 30,      // 最早的一部最多等几分钟（老版本 App 一部一部提交的最多 10 分钟）
                  smart: true,        // 2.9 智能凑批：所有人加起来凑不满 batchMin 时按这会儿能凑到的几部开（关了 = 2.8：固定凑够 batchMin）
                  xfers: 16,         // 批量传输：并行传输几个文件（rclone Transfers）
                  checkers: 16,       // 批量传输：并发核对几个（rclone Checkers）
                  basketMax: 50,      // 请求中心一次最多提交几条
                  overTraffic: 'hold',   // 3.4 PikPak 本月下载流量用完时：hold = 不传，等恢复；webdav = 走 WebDAV 接着传（会继续超额）
                  tvSub: 'ram2' };    // 剧集放在 /auto 下面哪个文件夹（PikPak 和 Dropbox 一样；空 = 直接放 /auto；2.8：片库也说认得才用）
/** 剧集区的名字：一层、不带斜杠（和传输 Worker 的 AUTO_TV_DIR、Stream 的 AUTO_TV_SUB 一致） */
const subOK = (s) => /^[A-Za-z0-9][A-Za-z0-9._-]{0,39}$/.test(s);
const b64 = (u8) => { let s = ''; for (const c of u8) s += String.fromCharCode(c); return btoa(s); };
const unb64 = (s) => Uint8Array.from(atob(s), c => c.charCodeAt(0));
async function secretKey(env){
  if (!env.ADMIN_KEY) throw err('还没配 ADMIN_KEY', { conf: 1 });
  const h = await crypto.subtle.digest('SHA-256', new TextEncoder().encode('cuven-tj:' + env.ADMIN_KEY));
  return crypto.subtle.importKey('raw', h, 'AES-GCM', false, ['encrypt', 'decrypt']);
}
async function seal(env, text){
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const ct = new Uint8Array(await crypto.subtle.encrypt({ name: 'AES-GCM', iv }, await secretKey(env), new TextEncoder().encode(text)));
  const out = new Uint8Array(12 + ct.length); out.set(iv); out.set(ct, 12);
  return b64(out);
}
async function unseal(env, s){
  if (!s) return '';
  try {
    const u = unb64(s);
    const pt = await crypto.subtle.decrypt({ name: 'AES-GCM', iv: u.slice(0, 12) }, await secretKey(env), u.slice(12));
    return new TextDecoder().decode(pt);
  } catch { return ''; }
}
async function loadCfg(env){
  const raw = (await kvGet(env, 'cfg')) || {};
  const cfg = { ...CFG_DEF, ...raw };
  cfg.pkPass = raw.pkPassEnc ? await unseal(env, raw.pkPassEnc) : '';
  delete cfg.pkPassEnc;
  return cfg;
}
async function saveCfg(env, patch){
  const raw = (await kvGet(env, 'cfg')) || {};
  const next = { ...raw };
  if (typeof patch.pkUser === 'string') next.pkUser = patch.pkUser.trim().slice(0, 120);
  if (typeof patch.pkPass === 'string' && patch.pkPass) next.pkPassEnc = await seal(env, patch.pkPass.slice(0, 200));
  if (patch.pkClear){ next.pkUser = ''; delete next.pkPassEnc; }
  if (['rel', 'std', 'season', 'nest', 'dot'].includes(patch.tpl)) next.tpl = patch.tpl;
  if (['en', 'cn', 'cnen'].includes(patch.lang)) next.lang = patch.lang;
  if (typeof patch.grp === 'string') next.grp = patch.grp.slice(0, 40);
  if (patch.userCap != null) next.userCap = clamp(parseInt(patch.userCap, 10) || LIMIT.userActive, 1, 100);
  if (patch.globalCap != null) next.globalCap = clamp(parseInt(patch.globalCap, 10) || LIMIT.globalActive, 1, 1000);
  if (patch.paused != null){
    /* 3.4：pausedHours = 暂停几个小时，到点定时任务自己恢复（tick）；不给 = 一直停到有人关（老行为）。
       已经带着时间在暂停、又存了一次 paused: true（面板存别的设置时会一起带上）：时间留着；要改成一直停，明说 pausedHours: 0 */
    const h = patch.pausedHours == null || patch.pausedHours === '' ? null : Number(patch.pausedHours) || 0;
    const keep = h === null && raw.paused && raw.pausedUntil > now();
    next.paused = !!patch.paused;
    if (!next.paused) delete next.pausedUntil;
    else if (h > 0) next.pausedUntil = now() + clamp(h * HOUR, MIN, 30 * DAY);
    else if (!keep) delete next.pausedUntil;
  }
  /* 3.4.1 控制台的刹车：{ why } 或者一句话 = 停掉自己起的传输、不开新的；null / false / '' = 放开（等着的马上叫醒） */
  if (patch.copyHold !== undefined){
    const h = patch.copyHold;
    if (h) next.copyHold = { why: String((typeof h === 'object' ? h.why : h === true ? '' : h) || '控制台让先停').slice(0, 200), at: (raw.copyHold && raw.copyHold.at) || now(),
                                 until: Number(h.hours) === 0 && h.hours != null && h.hours !== '' ? 0 : now() + clamp(Number(h.hours) || LIMIT.holdHours, 0.1, 720) * HOUR };      // 3.5：到点自己放开
    else {
      delete next.copyHold;
      if (raw.copyHold) await (await db(env)).prepare(`UPDATE tj_req SET next = ? WHERE stage IN ('ready', 'copy') AND json_valid(data) AND json_extract(data, '$.wait') = 'copyhold'`).bind(now()).run();
    }
  }
  if (['hold', 'webdav'].includes(patch.overTraffic)) next.overTraffic = patch.overTraffic;     // 3.4
  if (patch.autoReady != null) next.autoReady = !!patch.autoReady;
  if (patch.tagNames != null) next.tagNames = !!patch.tagNames;
  if (patch.pkSlots != null) next.pkSlots = clamp(parseInt(patch.pkSlots, 10) || CFG_DEF.pkSlots, 1, 20);
  if (patch.vpsSlots != null) next.vpsSlots = clamp(parseInt(patch.vpsSlots, 10) || CFG_DEF.vpsSlots, 1, 8);
  /* 批量（2.6） */
  const num = (k, lo, hi) => { if (patch[k] != null) next[k] = clamp(parseInt(patch[k], 10) || CFG_DEF[k], lo, hi); };
  if (patch.batch != null) next.batch = !!patch.batch;
  if (patch.smart != null) next.smart = !!patch.smart;          // 2.9 智能凑批
  num('batchMax', 1, LIMIT.batchMax); num('batchMin', 1, LIMIT.batchMax); num('batchWait', 1, 24 * 60);
  num('xfers', 1, 16); num('checkers', 1, 16); num('basketMax', 1, LIMIT.basketMax);
  if (typeof patch.tvSub === 'string'){ const s = patch.tvSub.trim(); if (!s || subOK(s)) next.tvSub = s; }
  /* 凑批的下限不能比一批最多几部还大 */
  if ((next.batchMin ?? CFG_DEF.batchMin) > (next.batchMax ?? CFG_DEF.batchMax)) next.batchMin = next.batchMax ?? CFG_DEF.batchMax;
  if (next.pkUser !== raw.pkUser || next.pkPassEnc !== raw.pkPassEnc){ await kvDel(env, 'pk:tok'); PK_MEM = null; PK_FAIL = null;
    /* 3.4：换了 PikPak 账号：额度、空间是旧账号的，作废；流量用完的记号马上重新探 */
    await kvDel(env, 'pk:quota'); await kvDel(env, 'pk:space');
    /* 3.4.1：以前推的没记账号：换之前补上旧账号，后面才认得出它们不在新账号上 */
    if (next.pkUser !== raw.pkUser && raw.pkUser)
      await (await db(env)).prepare(`UPDATE tj_req SET data = json_set(data, '$.acct', ?) WHERE stage IN ('download', 'clean', 'check', 'rename', 'ready', 'copy', 'verify')
          AND json_valid(data) AND json_extract(data, '$.acct') IS NULL`).bind(acctOf(raw)).run();
    if (next.pkUser !== raw.pkUser){
      /* 3.4.3：新账号：旧账号的流量记号、/auto 的文件夹编号都不作数；等着的分批放行，旧账号上的叫醒去重推 */
      await kvDel(env, 'auto:id'); await kvDel(env, 'tv:id'); await kvDel(env, 'pk:verify'); await kvDel(env, 'pk:slow');
      const had = await kvGet(env, 'pk:traffic');
      await kvDel(env, 'pk:traffic');
      if (raw.pkUser && next.pkUser) await relStart(env, 'acct', !!(had && had.at && !had.off));
    } else {
      const v = await kvGet(env, 'pk:traffic');
      if (v && v.at && !v.off) await kvPut(env, 'pk:traffic', { ...v, n: 0, nextAt: 0, web: 0 });
    }
  }
  await kvPut(env, 'cfg', next);
  return loadCfg(env);
}
/** 哪个 PikPak 账号（3.4.1）：散列的前 8 位，不记账号本身 */
const acctOf = (cfg) => cfg.pkUser ? md5('tj:' + String(cfg.pkUser).trim().toLowerCase()).slice(0, 8) : '';
const mask = (u) => { u = String(u || ''); const i = u.indexOf('@'); return !u ? '' : i > 0 ? u.slice(0, Math.min(2, i)) + '***' + u.slice(i) : u.slice(0, 3) + '***' + u.slice(-2); };

/* ══════════════════════════════════════════════════════════════════
   一轮的上下文：子请求预算 + 时间预算 + 这一轮里共用的缓存 + 依赖健康 + 写入缓冲
   ══════════════════════════════════════════════════════════════════ */
function context(env, cfg, budget){
  return { env, cfg, n: 0, max: budget || LIMIT.fetches, t0: now(), memo: {}, health: null, logs: null, pending: null, slots: null };
}
/** read = 只读的调用（问进度、列目录、核对）：截止时刻快到了就把超时缩短。
    有副作用的（开传输、改名、推送、挪 / 删文件）不缩短：缩短了会「那边做了、这边没收到回答」，下一轮再做一遍；
    剩的时间不够一个完整的超时就这一轮不发，下一轮再做（2.7） */
async function xfetch(c, url, init = {}, ms = 25000, read = false){
  /* over = 这一轮撞上预算几次（2.6，记进 tick:last）：c.n 到不了 42 以上，光看用了几个看不出这一轮有没有被预算掐掉 */
  if (c.n >= c.max){ c.over = (c.over || 0) + 1; throw err('这一轮的子请求用完了，下一轮接着做', { budget: 1 }); }
  /* 一轮的截止时刻（2.7）：一轮不会跑过租约，下一分钟的定时任务不会和这一轮推进同一条 */
  if (c.end){
    const left = c.end - now();
    if (left < (read ? LIMIT.minCall : ms)){ c.over = (c.over || 0) + 1; throw err('这一轮的时间快用完了，下一轮接着做', { budget: 1 }); }
    if (read) ms = Math.min(ms, left);
  }
  c.n++;
  const ac = new AbortController();
  const timer = setTimeout(() => ac.abort(), ms);
  try { return await fetch(url, { ...init, signal: ac.signal }); }
  catch (e){ throw err((e && e.name === 'AbortError' ? '超时：' : '连不上：') + new URL(url).host, { net: 1 }); }
  finally { clearTimeout(timer); }
}
async function readJSON(r){
  const txt = await r.text().catch(() => '');
  try { return txt ? JSON.parse(txt) : {}; } catch { return { error: txt.slice(0, 160) || ('HTTP ' + r.status) }; }
}

/* ══════════════════════════════════════════════════════════════════
   依赖的健康：熔断
   四个外部依赖：影片库（lb）、传输 / VPS（vps）、PikPak（pikpak）、TMDB 分季（stream）。
   同一个依赖连续 3 次「暂时性」失败（连不上、超时、5xx、429）就熔断 2 分钟：这一轮和后面几轮都不再碰它，
   要用它的请求原地等——不算出错次数、不换规格、不会因为对方抖一下就把一部片判死。
   到期放一次试探（半开）：通了就恢复；又失败就再熔断，时间翻倍（2 → 4 → 8 → 15 分钟封顶）。
   逻辑错误（4xx：参数不对、文件夹不在、作业没了）不算依赖坏了；影片库 409（源闸门忙，2.8 起）也不算，照 Retry-After 再来；
   影片库回 503 + pk（它那边的 PikPak 登录不上，2.8 复查）也不算，原地等 10 分钟（pushHold）。
   状态存在 tj_kv 的 health 里，控制面板看得到。
   ══════════════════════════════════════════════════════════════════ */
const DEPS = { lb: '影片库', vps: '传输（VPS）', pikpak: 'PikPak', stream: '片库 / TMDB' };
/** 每一步要用哪些依赖：熔断中的不去碰 */
const STAGE_DEPS = { queued: ['lb'], download: ['pikpak'], clean: ['pikpak'], check: ['vps'], rename: ['vps'], ready: [],
                     copy: ['vps'], verify: ['vps'], purge: ['vps'], release: [] };
/** logic = 对方明确回的「不行」（传输 Worker 910 的 409 nofilter / exists），不是对方坏了 */
const transientErr = (e) => !!(e && !e.traffic && !e.switching && !e.budget && !e.circuit && !e.logic && (e.net || e.status >= 500 || e.status === 429 || e.status === 409));
async function loadHealth(env){
  const h = (await kvGet(env, 'health')) || {};
  for (const k of Object.keys(DEPS)) h[k] = { fails: 0, trips: 0, open: 0, err: '', ok: 0, bad: 0, ...(h[k] || {}) };
  return h;
}
function depOpenUntil(c, dep){
  const h = c.health && c.health[dep];
  return h && h.open > now() ? h.open : 0;
}
function depResult(c, dep, e){
  if (!c.health) return;
  const h = c.health[dep], t = now();
  /* 3.5：要人改设置的（口令不对、没有这个远端）：记在这个依赖上，等着它的每一条都说得清要做什么；通了就清掉 */
  const fix = needFix(e);
  if (fix && h.fix !== fix){ h.fix = fix; h.fixAt = t; c.healthDirty = true; }
  if (!e && h.fix){ delete h.fix; delete h.fixAt; c.healthDirty = true; }
  if (!e){
    if (h.fails || h.trips || h.open){ h.fails = 0; h.trips = 0; h.open = 0; c.healthDirty = true; }
    if (t - h.ok > MIN){ h.ok = t; c.healthDirty = true; }
    return;
  }
  /* 影片库 409（源闸门忙，2.8）：影片库好好的、只是这会儿在给别的源干活，照 Retry-After 再来就行，不算它坏了。
     503 + pk（acct，2.8 复查）：影片库好好的，是它那边的 PikPak 账号登录不上，照 pushHold 原地等，也不算它坏了 */
  if (!transientErr(e) || e.busy || e.acct) return;
  const halfOpen = h.open && h.open <= t;
  h.err = String(e.message || e).slice(0, 160); h.bad = t; h.fails++; c.healthDirty = true;
  if (halfOpen || h.fails >= 3){ h.trips = Math.min(h.trips + 1, 4); h.open = t + Math.min(15, 2 ** h.trips) * MIN; h.fails = 0; }
}
async function depCall(c, dep, fn){
  const until = depOpenUntil(c, dep);
  if (until) throw err(DEPS[dep] + '暂时不可用，约 ' + Math.max(1, Math.ceil((until - now()) / MIN)) + ' 分钟后再试', { circuit: dep, until });
  try { const v = await fn(); depResult(c, dep, null); return v; }
  catch (e){ depResult(c, dep, e); throw e; }
}

/* ── 影片库（lb.cuven.us）── */
async function lb(c, path, init){
  if (!c.env.LB_GATE) throw err('还没配 LB_GATE（影片库的 GATE 口令）', { conf: 1 });
  const read = !(init && init.method && init.method !== 'GET');          // 推送、建文件夹是 POST
  return depCall(c, 'lb', async () => {
    const r = await xfetch(c, base(c.env, 'LB_BASE', 'https://lb.cuven.us') + path, {
      ...(init || {}), headers: { 'x-gate': c.env.LB_GATE, 'content-type': 'application/json', ...((init || {}).headers || {}) } }, LIMIT.lbMs, read);
    const j = await readJSON(r);
    if (!r.ok){
      /* 2.8：409 = 源闸门忙（影片库 v7.2 带 Retry-After）：busy，熔断不算它（depResult），advance 照 Retry-After 再排上（最多 2 分钟）；
         body 交出去：推送回 404 gone（文件夹不在了）、503 auth / captcha 要看它 */
      const busy = r.status === 409;
      /* 2.8 复查：503 + pk（v7.2 pkResp：影片库那边 PikPak 登录不上 / 要验证码 / 登录冷却中）= 影片库自己好好的，
         熔断不算它（depResult），这一条和这一轮后面的照 pushHold 原地等（advance / stQueued）。
         原因：以前算进熔断，等 10 分钟放一次试探、又是 503，又记一次，几次就把影片库熔断了，版本表、目录页都跟着不能问 */
      const acct = r.status === 503 && j.pk ? 1 : 0;
      const e = err('影片库：' + (j.error || 'HTTP ' + r.status), { status: r.status, net: r.status >= 500 ? 1 : 0, lb: 1, body: j,
        ...(busy ? { busy: 1, wait: retryAfter(r, j) } : {}), ...(acct ? { acct: 1 } : {}) });
      /* 404 gone（v7.2）：PikPak 上的文件夹不在了（被人删了）。不管是推送、列文件夹还是建文件夹碰上的，缓存的 /auto、剧集区编号都作废，
         下一次 autoFolder / tvFolder 重新问影片库找 / 建（以前只有推送的消息里写着「文件夹不在了」才清，列的时候碰上一直用着旧编号） */
      if (folderGone(e)) await forgetFolders(c);
      throw e;
    }
    return j;
  });
}
/** Retry-After（秒）→ 毫秒；没有就看正文的 wait（影片库 409 也带），都没有算 5 秒 */
function retryAfter(r, j){
  const s = parseInt(r.headers.get('retry-after') || '', 10);
  return (s > 0 ? s : Number(j && j.wait) > 0 ? Number(j.wait) : 5) * 1000;
}
/** 影片库说推送的目标文件夹不在了（v7.2：404 + gone；更早的版本只在消息里写着） */
const folderGone = (e) => !!(e && ((e.status === 404 && e.body && e.body.gone) || /文件夹不在了/.test(e.message || '')));
const lbVersions = (c, src, id, season) =>
  lb(c, '/api/link/versions?src=' + src + '&id=' + id + (season ? '&season=' + season : ''));

/* ── 传输（transfer.cuven.us，VPS 上的 rclone）──
   传输 Worker 908 起自己会对 52x 重试；到这里还是 5xx，说明 VPS 那头真的有问题，算进熔断。
   422 是 rclone 自己回的逻辑错（作业没了、文件夹不在），不算 VPS 坏了 */
/** 只读的传输调用（2.7：一轮快到截止时刻时可以缩短超时）；别的（copy / rename / organize / purge / stop / batch-copy / batch-purge）都有副作用 */
/* 3.5.1 换 PikPak 账号（传输 925 分步换）：这几个接口回 503 { code: 'switching' }，在传的作业会被停掉 */
const SW_OPS = new Set(['copy', 'batch-copy', 'rename', 'organize', 'check', 'verify', 'batch-verify', 'purge', 'batch-purge', 'pikpak-probe']);
const SW_TEXT = '正在换 PikPak 账号，换完接着传';
/** 作业是被停掉的（换号、有人在面板里停），不是自己出错 */
const CUT = /context cancell?ed|job (was )?(stopped|cancell?ed)|operation was cancell?ed/i;
/** 刚换过（最后一次看到 switching 在 10 分钟内）：这边的账号可能还没存，「找不到」不能当真 */
const swRecent = (c) => now() - (c.memo.swAt || 0) < 10 * MIN;
function swWait(c, r){ r.d.wait = 'switch'; r.note = SW_TEXT; r.next = now() + MIN; }
/** 被停掉的作业：换号的不限次数；不是换号的一条最多 5 次，再多就照出错算 */
function cutFree(c, r){
  if (swRecent(c)) return true;
  r.d.cutN = (r.d.cutN || 0) + 1;
  return r.d.cutN <= 5;
}
const TF_READ = new Set(['ping', 'job', 'jobs', 'exists', 'check', 'verify', 'batch-verify']);
async function tf(c, op, body, ms){
  if (!c.env.LINK_KEY) throw err('还没配 LINK_KEY（传输 Worker 的 LINK_KEY）', { conf: 1 });
  /* 3.5.1：这一轮已经知道在换号：会被挡的那几个接口不用再问 */
  if (c.memo.sw && SW_OPS.has(op)) throw err(SW_TEXT, { tf: 1, status: 503, switching: 1 });
  return depCall(c, 'vps', async () => {
    const r = await xfetch(c, base(c.env, 'TRANSFER_BASE', 'https://transfer.cuven.us') + '/api/link/' + op, {
      method: 'POST', headers: { 'x-cuven-link': c.env.LINK_KEY, 'content-type': 'application/json' }, body: JSON.stringify(body || {}) },
      ms || 60000, TF_READ.has(op));
    const j = await readJSON(r);
    if (!r.ok && j.code === 'switching'){
      c.memo.sw = 1; c.memo.swAt = now();
      await kvPut(c.env, 'tf:switch', { at: now() }, HOUR).catch(() => {});
      throw err(SW_TEXT, { tf: 1, status: r.status, body: j, switching: 1 });
    }
    /* 3.4：PikPak 本月下载流量用完了（rclone 的原生 pikpak 后端报的）：记下，advance 原地等，不算 VPS 坏了 */
    if (!r.ok && PK_TRAFFIC.test(String(j.error || ''))){
      await pkTrafficMark(c, j.error, 'rclone');
      throw err('传输：' + trafficText(c.memo.pkt), { status: r.status, tf: 1, body: j, traffic: 1 });
    }
    if (!r.ok) throw err('传输：' + (j.error || 'HTTP ' + r.status), { status: r.status, net: r.status >= 500 ? 1 : 0, tf: 1, body: j,
                                                                    logic: r.status === 409 && (j.nofilter || j.exists) ? 1 : 0 });
    return j;
  });
}

/* ── 传输 Worker 会什么（910 起 ping 回 caps: ['sub', 'batch'] 和剧集区的名字 tv）：存 tj_kv，30 分钟问一次。
   问不到（VPS 熔断、连不上）就用上一次的；从来没问到过 = 不知道：剧集照旧放 /auto，凑批先等着。这里从不抛错 ── */
async function tfCaps(c){
  if (c.memo.caps) return c.memo.caps;
  /* c.memo.tfv = 这一次调用里传输 Worker 的那一份（2.8：片库说的变了要重算 caps，不再去读 / 问一遍传输 Worker） */
  let v = c.memo.tfv;
  if (v === undefined){
    v = await kvGet(c.env, 'tf:caps').catch(() => null);
    if ((!v || now() - (v.at || 0) > LIMIT.capsEvery) && c.env.LINK_KEY && !depOpenUntil(c, 'vps') && c.n < c.max - 4){
      try {
        const p = await tf(c, 'ping', {});
        v = { caps: Array.isArray(p.caps) ? p.caps.map(String) : [], tv: String(p.tv || ''), core: String(p.core || ''), at: now(),
              dsts: Array.isArray(p.dsts) ? p.dsts.map(String).slice(0, 20) : [],
              nofilter: (v && v.nofilter) || 0 };
        await kvPut(c.env, 'tf:caps', v).catch(() => {});
      } catch {}
    }
    c.memo.tfv = v;
  }
  return (c.memo.caps = capsOf(c.cfg, v, await stSub(c)));
}
/** 剧集区的名字两边要一样（这里的 tvSub、传输 Worker 的 AUTO_TV_DIR），对不上就照旧放 /auto（不然传输 Worker 回 400）。
    2.8：片库（Stream）也得说它读的是同一个名字（st = tj_kv 的 st:sub）才放剧集区：片库是老版本（不扫 /auto/ram2，说的是 ''）、
    从来没问到过（st = null）、读的是别的名字 → 照旧放 /auto，不然剧集传完了 App 里看不到。
    tfSub = 光看传输 Worker 能不能放剧集区；sub = 真正用的（两边都点头）；stream = 片库说的（null = 还不知道）；
    stWhy = 片库说 '' 的时候为什么（2.8 复查：old 老版本 / off 关了 AUTO_FOLDER / flat 没开剧集区，面板照实写） */
function capsOf(cfg, v, st){
  const want = cfg.tvSub || '';
  const stream = st && typeof st.sub === 'string' ? st.sub : null;
  const sv = { want, stream, stAt: stream === null ? 0 : Number(st.at) || 0, stOk: !!want && stream === want,
               stWhy: stream === '' ? String(st.why || '') : '' };
  if (!v) return { known: false, batch: false, sub: '', tfSub: '', tv: '', ...sv };
  const caps = v.caps || [];
  const mismatch = !!(want && caps.includes('sub') && v.tv && v.tv !== want);
  const tfSub = want && caps.includes('sub') && !mismatch ? want : '';
  return { known: true, batch: caps.includes('batch') && !(v.nofilter > now()), xf: caps.includes('xf'), dst: caps.includes('dst'), probe: caps.includes('probe'), dsts: caps.includes('dst') && Array.isArray(v.dsts) ? v.dsts : [], sub: tfSub && sv.stOk ? tfSub : '', tfSub,
           tv: v.tv || '', core: v.core || '', nofilter: v.nofilter > now() ? v.nofilter : 0, mismatch, ...sv };
}
async function capsSet(c, patch){
  const v = { caps: [], tv: '', at: now(), ...((await kvGet(c.env, 'tf:caps').catch(() => null)) || {}), ...patch };
  await kvPut(c.env, 'tf:caps', v).catch(() => {});
  c.memo.tfv = v;
  c.memo.caps = capsOf(c.cfg, v, await stSub(c));
}

/* ── 片库认的剧集区（2.8）：片库 v25.4 起在 /api/auto/sync 的回包里带 tvSub = 它读的剧集区（没开分层 = ''）；
   老版本没有这个字段（很老的没有这个接口，404）→ 当 ''。每次真问到片库（streamSync）就记下它说的：存 tj_kv 的 st:sub = { sub, at }，
   没变不写（只在 at 旧过 6 小时的时候顺手更新一下，免得每一轮都去问一遍）；一次调用里只读一次（c.memo.stSub）。
   从来没问到过 = 不知道：剧集照旧放 /auto ── */
async function stSub(c){
  if (c.memo.stSub === undefined){
    const v = await kvGet(c.env, 'st:sub').catch(() => null);
    c.memo.stSub = v && typeof v.sub === 'string' ? v : null;
  }
  return c.memo.stSub;
}
/** why（2.8 复查）：片库说 '' 的时候为什么 —— old = 老版本（回包没有 tvSub / 没有这个接口 404）、off = 关了 AUTO_FOLDER、
    flat = v25.4 起没开剧集区（AUTO_TV_SUB=off，明说 ''）。分流只看 sub；why 变了也写一次（面板照实写），没变不写 */
async function stSubNote(c, sub, why){
  c.memo.stTried = 1;                               // 这一次调用已经问到片库了：stSubCheck 不用再问
  const old = await stSub(c), t = now();
  why = sub === '' ? String(why || '') : '';
  const same = !!old && old.sub === sub && String(old.why || '') === why;
  if (same && t - (Number(old.at) || 0) <= LIMIT.stSubEvery) return;
  const v = { sub, at: t, ...(why ? { why } : {}) };
  if (!old || old.sub !== sub) c.memo.caps = null;  // 片库说的变了：这一次调用后面推的剧集按新的放（tfCaps 重算）
  c.memo.stSub = v;
  await kvPut(c.env, 'st:sub', v).catch(() => {});
}
/** 6 小时没人问过片库（或者从来没问过）：顺手问一次（不带名字的 streamSync，只读）。一次调用最多一次；
    这边没开剧集区（tvSub 空）不用问；片库熔断中、子请求预算不够（剩的不到 5 个）就不问，用上一次的。从不抛错。
    2.8 复查：上一次顺手问没问成（st:try，30 分钟过期）也不问。原因 = 口令不对（401 / 403）不抛错、不熔断，st:sub 一直是旧的 / 空的，
    定时任务一分钟一轮、每一轮最后都要再问一遍（一天 1440 次，每次占这一轮一个子请求）；5xx、连不上也是熔断之前每轮一次。
    预算 / 时间不够、这一下没发出去的不记（不算问过） */
async function stSubCheck(c){
  if (c.memo.stTried || !c.cfg.tvSub) return;
  c.memo.stTried = 1;
  const st = await stSub(c);
  if (st && now() - (Number(st.at) || 0) <= LIMIT.stSubEvery) return;
  if (depOpenUntil(c, 'stream') || c.n >= c.max - 4) return;
  if (await kvGet(c.env, 'st:try').catch(() => null)) return;
  let why = '';
  try { const s = await streamSync(c, [], false); if (typeof s.tvSub !== 'string') why = s.why || '片库没说它读哪个剧集区'; }
  catch (e){ if (e.budget || e.circuit) return; why = String((e && e.message) || e); }
  if (why) await kvPut(c.env, 'st:try', { at: now(), err: why.slice(0, 160) }, LIMIT.stTryEvery).catch(() => {});
}
/** 结果不明的那一次推到了哪个区（2.8 复查）：pushTry.sub（'' = /auto）。带 check 再推得推回同一个 parent：影片库 v7.2 只在
    同一个 parent 里找上一次的任务，这时候按片库说的重新决定、片库说的中途变了，就推到另一个区、找不到、建第二个云下载任务，
    头一个晾在老地方（老版本片库看不到、没人清），还多用一次每天的云下载。
    复查之前记下的 pushTry 没有 sub：那时候只看传输 Worker（tfSub）。传输 Worker 已经不认那个区了（降级、改了名字）才重新决定 */
async function pushSubAgain(c, pt){
  const caps = await tfCaps(c);
  const s = typeof pt.sub === 'string' ? pt.sub : caps.tfSub;
  return !s || !caps.known || s === caps.tfSub ? s : await tvSubFor(c);
}
/** 剧集推进哪个文件夹（2.8）：传输 Worker 认得剧集区、片库也说它读的是这个名字 → /auto/<tvSub>；不然照旧 /auto（返回 ''）。
    传输 Worker 那边就不行的不用问片库；片库的回答旧了先顺手问一次（stSubCheck） */
async function tvSubFor(c){
  if (!(await tfCaps(c)).tfSub) return '';
  await stSubCheck(c);
  return (await tfCaps(c)).sub;
}
/** 剧集（在 /auto/ram2 里的）给传输 Worker 的每个调用都带上 sub；改名时 to = 改完放哪儿（同一个区） */
const withSub = (r, o, move) => r.d.sub ? { ...o, sub: r.d.sub, ...(move ? { to: r.d.sub } : {}) } : o;
/** 批量接口里的一条，和它在回包里的 key（sub/名字，电影就是名字） */
const bItem = (r) => ({ item: r.d.item, kind: r.d.kind, sub: r.d.sub || '' });
const bKey = (r) => r.d.sub ? r.d.sub + '/' + r.d.item : r.d.item;
const autoPath = (c, r) => (c.env.AUTO_DIR || 'auto') + '/' + (r.d.sub ? r.d.sub + '/' : '') + r.d.item;

/* ── TMDB：一季已经播出的集数（标题里没写总集数时用来核对整季；问不到就当不知道）── */
async function airedCount(c, id, season){
  try {
    return await depCall(c, 'stream', async () => {
      const r = await xfetch(c, base(c.env, 'STREAM_BASE', 'https://stream.cuven.online') + '/api/tmdb/season?id=' + id + '&season=' + season, {}, 20000, true);
      if (r.status >= 500) throw err('TMDB：HTTP ' + r.status, { status: r.status, net: 1 });
      if (!r.ok) return 0;
      const j = await readJSON(r);
      const today = new Date().toISOString().slice(0, 10);
      const eps = (j.episodes || []).filter(e => e && e.ep > 0);
      return { total: eps.length, aired: eps.filter(e => e.air_date && e.air_date <= today).length };
    });
  } catch (e){ if (e.budget) throw e; return 0; }
}

/* ── 片库（Stream Worker v25.1+）：马上重看一眼 Dropbox 的 /auto，回这几个名字收录了没有 ──
   电影是 /auto 里的那个文件名，剧集是 /auto 里的那个文件夹名。
   老版本没有这个接口（404）、关了 AUTO_FOLDER、口令不对（401 / 403）→ { off }：照旧等工作人员发行。
   2.8：回包里的 tvSub（v25.4 起：它读的剧集区）顺手记下（stSubNote）：老版本没有这个字段、404、关了 AUTO_FOLDER 都记 ''；
   口令不对（401 / 403）、出错没问成的不记（还是上一次的）。2.8 复查：'' 带上为什么（tvWhy：old / off / flat，面板照实写） */
async function streamSync(c, items, tv, codes, tmdbs){
  const s = await depCall(c, 'stream', async () => {
    const q = new URLSearchParams();
    for (const n of items) q.append('item', n);
    for (const k of codes || []) q.append('code', k);
    for (const k of tmdbs || []) q.append('tmdb', k);
    if (tv) q.set('tv', '1');
    const headers = c.env.STREAM_SYNC_KEY ? { 'x-sync-key': c.env.STREAM_SYNC_KEY } : {};
    /* 让片库重看一眼 /auto、回收录了没有：重复问没有坏处，算只读 */
    const r = await xfetch(c, base(c.env, 'STREAM_BASE', 'https://stream.cuven.online') + '/api/auto/sync?' + q, { method: 'POST', headers }, 30000, true);
    if (r.status === 404) return { off: 1, why: '片库是老版本，没有 /api/auto/sync', tvSub: '', tvWhy: 'old' };
    if (r.status === 401 || r.status === 403) return { off: 1, locked: 1, why: '片库要口令（STREAM_SYNC_KEY 和它的 AUTO_SYNC_KEY 对不上）' };
    if (r.status === 423) return { off: 1, locked: 1, why: '片库锁着' };
    if (r.status >= 500 || r.status === 429) throw err('片库：HTTP ' + r.status, { status: r.status, net: 1 });
    const j = await readJSON(r);
    if (!r.ok) throw err('片库：' + (j.error || 'HTTP ' + r.status), { status: r.status });
    if (j.off) return { off: 1, why: '片库关了 AUTO_FOLDER', tvSub: '', tvWhy: 'off' };
    const tvSub = typeof j.tvSub === 'string' ? j.tvSub.trim().slice(0, 64) : '';
    return { has: j.has || {}, where: j.where || null, found: j.found || null, root: j.root || '',
             tvSub, tvWhy: tvSub ? '' : typeof j.tvSub === 'string' ? 'flat' : 'old' };
  });
  if (typeof s.tvSub === 'string') await stSubNote(c, s.tvSub, s.tvWhy);
  return s;
}

/* ══════════════════════════════════════════════════════════════════
   PikPak（清洗用；协议同影片库 Worker 的那一份，设备号另起一个，两边各是各的会话）
   ══════════════════════════════════════════════════════════════════ */
const PK = {
  cid: 'YNxT9w7GMdWvEOKa', secret: 'dbw2OtmVEeuUvIptb1Coyg', ver: '1.47.1', pkg: 'com.pikcloud.pikpak',
  salts: ['Gez0T9ijiI9WCeTsKSg3SMlx', 'zQdbalsolyb1R/', 'ftOjr52zt51JD68C3s', 'yeOBMH0JkbQdEFNNwQ0RI9T3wU/v', 'BRJrQZiTQ65WtMvwO',
          'je8fqxKPdQVJiy1DM6Bc9Nb1', 'niV', '9hFCW2R1', 'sHKHpe2i96', 'p7c5E6AcXQ/IJUuAEC9W6', '', 'aRv9hjc9P+Pbn+u3krN6',
          'BzStcgE8qVdqjEH16l4', 'SqgeZvL5j9zoHP95xWHt', 'zVof5yaJkPe3VFpadPof'],
  ua: 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36',
  signin: 'https://user.mypikpak.com/v1/auth/signin',
  user: 'https://user.mypikpak.com', api: 'https://api-drive.mypikpak.com',
};
const MD5_S = [7, 12, 17, 22, 5, 9, 14, 20, 4, 11, 16, 23, 6, 10, 15, 21];
const MD5_K = Array.from({ length: 64 }, (_, i) => Math.floor(Math.abs(Math.sin(i + 1)) * 4294967296) >>> 0);
function md5(str){
  const b = new TextEncoder().encode(String(str)), n = b.length;
  const w = new Uint32Array((((n + 8) >> 6) + 1) * 16);
  for (let i = 0; i < n; i++) w[i >> 2] |= b[i] << ((i & 3) * 8);
  w[n >> 2] |= 0x80 << ((n & 3) * 8);
  w[w.length - 2] = (n * 8) >>> 0;
  w[w.length - 1] = Math.floor(n / 0x20000000);
  let a = 0x67452301, bb = 0xefcdab89, c = 0x98badcfe, d = 0x10325476;
  for (let i = 0; i < w.length; i += 16){
    let A = a, B = bb, C = c, D = d;
    for (let j = 0; j < 64; j++){
      let f, g;
      if (j < 16){ f = (B & C) | (~B & D); g = j; }
      else if (j < 32){ f = (D & B) | (~D & C); g = (5 * j + 1) & 15; }
      else if (j < 48){ f = B ^ C ^ D; g = (3 * j + 5) & 15; }
      else { f = C ^ (B | ~D); g = (7 * j) & 15; }
      const x = (A + f + MD5_K[j] + w[i + g]) | 0, s = MD5_S[(j >> 4) * 4 + (j & 3)];
      A = D; D = C; C = B;
      B = (B + ((x << s) | (x >>> (32 - s)))) | 0;
    }
    a = (a + A) | 0; bb = (bb + B) | 0; c = (c + C) | 0; d = (d + D) | 0;
  }
  let out = '';
  for (const v of [a, bb, c, d]) for (let k = 0; k < 4; k++) out += ((v >>> (k * 8)) & 255).toString(16).padStart(2, '0');
  return out;
}
const pkDevice = (cfg) => md5('cuven-tj:' + cfg.pkUser + ':' + cfg.pkPass);
function pkSign(dev, ts){
  let s = PK.cid + PK.ver + PK.pkg + dev + ts;
  for (const salt of PK.salts) s = md5(s + salt);
  return '1.' + s;
}
const PK_MSG = [
  [/invalid_account_or_password|account_not_found|password_error/i, 'PikPak 账号或密码不对（在控制面板重新填）'],
  [/captcha_invalid|captcha_required/i, 'PikPak 的人机验证没通过'],
  [/file_space_not_enough|space_not_enough|quota_exceed/i, 'PikPak 空间不够了'],
  [/too_many_requests|frequen/i, 'PikPak 说请求太频繁'],
  [/file_not_found|not_found/i, 'PikPak 上找不到这个文件 / 任务'],
  [/permission_denied|forbidden/i, 'PikPak 拒绝了这个操作'],
];
function pkError(j, status){
  const raw = String((j && (j.error_description || j.error)) || ('HTTP ' + status));
  const key = String((j && j.error) || '') + ' ' + raw;
  const hit = PK_MSG.find(([re]) => re.test(key));
  return err(hit ? hit[1] + '：' + raw.slice(0, 80) : 'PikPak：' + raw.slice(0, 140),
    { pk: 1, code: Number(j && j.error_code) || 0, perr: String((j && j.error) || ''), status, notFound: /not_found/i.test(key) });
}
/** soft（3.4）= 可有可无的（问额度）：问不成不算进熔断 */
async function pkJSON(c, method, url, body, headers, soft){
  const go1 = async () => {
    const r = await xfetch(c, url, { method, body: body == null ? undefined : JSON.stringify(body),
      headers: { 'content-type': 'application/json; charset=utf-8', accept: 'application/json', 'user-agent': PK.ua, ...(headers || {}) } },
      25000, method === 'GET');
    const txt = await r.text().catch(() => '');
    let j = null;
    try { j = txt ? JSON.parse(txt) : {}; } catch {}
    if (j && !j.error && r.status < 400) return j;
    if (!j) throw err('PikPak 回的不是 JSON（HTTP ' + r.status + '）', { pk: 1, status: r.status, net: r.status >= 500 ? 1 : 0 });
    const e = pkError(j, r.status);
    /* 3.4：本月下载流量用完了：账号的限制，不是 PikPak 坏了，也不是这一部出错 */
    if (PK_TRAFFIC.test(txt)){
      await pkTrafficMark(c, txt, 'pikpak');
      throw err(trafficText(c.memo.pkt), { pk: 1, status: r.status, traffic: 1 });
    }
    if (r.status >= 500 || r.status === 429 || /too_many_requests|frequen/i.test(e.perr || '')) e.net = 1;   // PikPak 那头忙：算暂时性的
    throw e;
  };
  return soft ? go1() : depCall(c, 'pikpak', go1);
}
async function pkCaptcha(c, action, meta){
  const dev = pkDevice(c.cfg);
  const j = await pkJSON(c, 'POST', PK.user + '/v1/shield/captcha/init', { client_id: PK.cid, action, device_id: dev, meta }, { 'x-device-id': dev });
  if (!j.captcha_token)
    throw err(j.url ? 'PikPak 要求人机验证（滑块），Worker 过不了：先用同一个账号在 PikPak 的 App 或网页上登录一次，过几分钟再试'
                    : 'PikPak 没给验证令牌', { pk: 1, captcha: 1 });
  return j.captcha_token;
}
const pkSignMeta = (c, sub) => { const t = String(now()); return { captcha_sign: pkSign(pkDevice(c.cfg), t), client_version: PK.ver, package_name: PK.pkg, user_id: sub || '', timestamp: t }; };
async function pkSignin(c){
  const u = String(c.cfg.pkUser).trim(), meta = {};
  if (/^[\w.+-]+@[\w-]+(\.[\w-]+)+$/.test(u)) meta.email = u;
  else if (/^\+?\d{11,18}$/.test(u)) meta.phone_number = u;
  else meta.username = u;
  const ct = await pkCaptcha(c, 'POST:' + PK.signin, meta);
  return pkJSON(c, 'POST', PK.user + '/v1/auth/signin',
    { client_id: PK.cid, client_secret: PK.secret, password: String(c.cfg.pkPass), username: u, captcha_token: ct }, { 'x-device-id': pkDevice(c.cfg) });
}
let PK_MEM = null, PK_FAIL = null;
async function pkAuth(c, force){
  if (!c.cfg.pkUser || !c.cfg.pkPass) throw err('还没在控制面板填 PikPak 账号和密码', { pk: 1, conf: 1 });
  const tag = md5('u:' + c.cfg.pkUser + ':' + c.cfg.pkPass).slice(0, 10);
  const fresh = (st) => st && st.u === tag && st.access && st.exp - 120000 > now();
  if (!force && fresh(PK_MEM)) return PK_MEM;
  let st = await kvGet(c.env, 'pk:tok');
  if (st && st.u !== tag) st = null;
  if (fresh(st) && (!force || !PK_MEM || st.access !== PK_MEM.access)) return (PK_MEM = st);
  if (PK_FAIL && PK_FAIL.tag === tag && now() < PK_FAIL.until) throw err(PK_FAIL.msg, { pk: 1, auth: 1, cool: 1 });
  let j = null;
  if (st && st.refresh){
    try { j = await pkJSON(c, 'POST', PK.user + '/v1/auth/token',
      { client_id: PK.cid, client_secret: PK.secret, grant_type: 'refresh_token', refresh_token: st.refresh }, { 'x-device-id': pkDevice(c.cfg) }); }
    catch (e){ if (e.budget || e.net) throw e; j = null; }
  }
  if (!j || !j.access_token){
    try { j = await pkSignin(c); }
    catch (e){
      if (!e.budget && !e.net){
        const bad = /invalid_account_or_password|account_not_found|password_error/i.test(e.perr || '');
        PK_FAIL = { tag, msg: e.message, until: now() + (bad ? 10 * MIN : MIN) };
      }
      e.auth = 1; throw e;
    }
  }
  if (!j.access_token) throw err('PikPak 登录没拿到令牌', { pk: 1, auth: 1 });
  PK_FAIL = null;
  st = { u: tag, access: j.access_token, refresh: j.refresh_token || (st && st.refresh) || '', sub: j.sub || (st && st.sub) || '',
         exp: now() + (Number(j.expires_in) || 7200) * 1000 };
  PK_MEM = st;
  await kvPut(c.env, 'pk:tok', st, 30 * DAY);
  return st;
}
async function pkCall(c, method, path, opt = {}){
  let st = await pkAuth(c), ct = '';
  let qs = '';
  if (opt.q){
    const sp = new URLSearchParams();
    for (const [k, v] of Object.entries(opt.q)){
      if (v == null || v === '') continue;
      if (Array.isArray(v)) v.forEach(x => sp.append(k, String(x))); else sp.append(k, String(v));
    }
    qs = '?' + sp.toString();
  }
  for (let i = 0; ; i++){
    const h = { authorization: 'Bearer ' + st.access, 'x-device-id': pkDevice(c.cfg) };
    if (ct) h['x-captcha-token'] = ct;
    try { return await pkJSON(c, method, PK.api + path + qs, opt.body, h, opt.soft); }
    catch (e){
      if (i >= 2 || e.budget || e.net || e.traffic) throw e;
      if (e.code === 16 || e.code === 4121 || e.code === 4122 || e.status === 401 || /unauthenticated|invalid_token/i.test(e.perr || '')){ st = await pkAuth(c, true); continue; }
      if (e.code === 9 || /captcha/i.test(e.perr || '')){ ct = await pkCaptcha(c, method + ':' + path, pkSignMeta(c, st.sub)); continue; }
      throw e;
    }
  }
}
/** 进行中 / 排队 / 出错的云下载任务（一轮只问一次，几条请求共用）。完成了的任务不在这里，去看文件 */
async function pkTasks(c){
  if (c.memo.tasks) return c.memo.tasks;
  const map = new Map();
  let token = '';
  for (let pg = 0; pg < 3; pg++){
    const j = await pkCall(c, 'GET', '/drive/v1/tasks', { q: { type: 'offline', thumbnail_size: 'SIZE_SMALL', limit: 200, page_token: token,
      filters: JSON.stringify({ phase: { in: 'PHASE_TYPE_RUNNING,PHASE_TYPE_PENDING,PHASE_TYPE_ERROR' } }) } });
    for (const t of (j.tasks || [])) if (t && t.id) map.set(String(t.id), t);
    token = j.next_page_token || '';
    if (!token) break;
  }
  return (c.memo.tasks = map);
}
/** 一个文件 / 文件夹的详情，没有了回 null。
    3.4：这个接口对单个文件会顺带取下载链接，本月下载流量用完时回 monthly_download_size_exceeded（线上 43 部卡在清洗就是它；列目录、挪、
    改名、对文件夹问都没事）。parents = 它可能在哪几个文件夹里：用完时先从这些文件夹的列表里找；列表里没有的才问
    （404 = 真没了；又报用完 = 在、但不知道在哪，往上抛，等恢复） */
async function pkFile(c, id, parents){
  const listed = async () => {
    for (const p of (typeof parents === 'function' ? await parents() : parents) || []){
      if (!p) continue;
      const f = (await kidList(c, p)).find(x => String(x.id) === String(id));
      if (f) return f;
    }
    return null;
  };
  const known = await pkTraffic(c);
  if (known){ const f = await listed(); if (f) return f; }
  try { return await pkCall(c, 'GET', '/drive/v1/files/' + encodeURIComponent(id), { q: { thumbnail_size: 'SIZE_SMALL' } }); }
  catch (e){
    if (e.notFound || e.status === 404) return null;
    if (e.traffic && !known){ const f = await listed(); if (f) return f; }
    throw e;
  }
}
/** 改名。3.4：万一改完了、回详情那一下报流量用完：看一眼列表，名字已经是新的就算改成了 */
async function pkRename(c, id, name, parent){
  try { await pkCall(c, 'PATCH', '/drive/v1/files/' + encodeURIComponent(id), { body: { name } }); }
  catch (e){
    if (!e.traffic || !parent) throw e;
    const f = (await kidList(c, typeof parent === 'function' ? await parent() : parent, true)).find(x => String(x.id) === String(id));
    if (!f || f.name !== name) throw e;
  }
}
/** 一个文件夹下面的东西（文件 + 文件夹，不进回收站里的） */
async function pkChildren(c, parent){
  const out = [];
  let token = '';
  for (let pg = 0; pg < 5; pg++){
    const j = await pkCall(c, 'GET', '/drive/v1/files', { q: { parent_id: parent || '', thumbnail_size: 'SIZE_SMALL', limit: 200,
      with_audit: 'false', page_token: token, filters: JSON.stringify({ trashed: { eq: false } }) } });
    for (const f of (j.files || [])) if (f && f.id) out.push(f);
    token = j.next_page_token || '';
    if (!token) break;
  }
  return out;
}
/** 往下翻几层，把文件都找出来 */
async function pkWalk(c, root, depth = 3){
  const files = [];
  let level = [root];
  for (let d = 0; d < depth && level.length; d++){
    const next = [];
    for (const id of level.slice(0, 12)){
      for (const f of await pkChildren(c, id)){
        if (f.kind === 'drive#folder') next.push(f.id);
        else files.push({ id: String(f.id), name: String(f.name || ''), size: Number(f.size) || 0, parent: String(f.parent_id || id) });
      }
    }
    level = next;
  }
  return files;
}
const pkMove = (c, ids, parent) => pkCall(c, 'POST', '/drive/v1/files:batchMove', { body: { ids, to: { parent_id: parent } } });
const pkTrash = (c, ids) => pkCall(c, 'POST', '/drive/v1/files:batchTrash', { body: { ids } });
const pkDelTasks = (c, ids, files) => pkCall(c, 'DELETE', '/drive/v1/tasks', { q: { task_ids: ids, delete_files: files ? 'true' : 'false' } });

/** /auto 的文件夹编号：问影片库（它往哪个网盘推，就以它看到的为准），没有就让它建一个 */
async function autoFolder(c, refresh){
  const name = String(c.env.AUTO_DIR || 'auto');
  if (!refresh && c.memo.auto) return c.memo.auto;
  if (!refresh){ const v = await kvGet(c.env, 'auto:id'); if (v && v.id && v.name === name) return (c.memo.auto = v.id); }
  const ls = await lb(c, '/api/pikpak?do=ls&parent=');
  let f = (ls.folders || []).find(x => x.name === name);
  if (!f) f = await lb(c, '/api/pikpak?do=mkdir', { method: 'POST', body: JSON.stringify({ parent: '', name }) });
  if (!f || !f.id) throw err('影片库没给出 /' + name + ' 的文件夹编号');
  await kvPut(c.env, 'auto:id', { id: String(f.id), name }, 7 * DAY);
  return (c.memo.auto = String(f.id));
}
/** 剧集区（/auto/ram2）的文件夹编号（2.6）：问影片库 /auto 下面有没有，没有就让它建一个；存 tj_kv，和 /auto 的一样 */
async function tvFolder(c, sub){
  if (c.memo.tv && c.memo.tv.name === sub) return c.memo.tv.id;
  const parent = await autoFolder(c);
  const v = await kvGet(c.env, 'tv:id');
  if (v && v.id && v.name === sub && v.parent === parent){ c.memo.tv = v; return v.id; }
  const ls = await lb(c, '/api/pikpak?do=ls&parent=' + encodeURIComponent(parent));
  let f = (ls.folders || []).find(x => x.name === sub);
  if (!f) f = await lb(c, '/api/pikpak?do=mkdir', { method: 'POST', body: JSON.stringify({ parent, name: sub }) });
  if (!f || !f.id) throw err('影片库没给出 /' + (c.env.AUTO_DIR || 'auto') + '/' + sub + ' 的文件夹编号');
  c.memo.tv = { id: String(f.id), name: sub, parent };
  await kvPut(c.env, 'tv:id', c.memo.tv, 7 * DAY);
  return c.memo.tv.id;
}
/** 这一条在 PikPak 上住哪个文件夹：剧集区的在 /auto/ram2，别的在 /auto */
const homeOf = (c, r) => r.d.sub ? tvFolder(c, r.d.sub) : autoFolder(c);
/** 文件夹不在了（2.8，影片库 v7.2 推送回 404 gone）：缓存的 /auto、剧集区的编号都清掉（剧集区在 /auto 下面，/auto 没了它也没了），
    下一次 autoFolder / tvFolder 重新问影片库找 / 建 */
async function forgetFolders(c){
  c.memo.auto = null; c.memo.tv = null;
  if (c.memo.kids) c.memo.kids.clear();
  await kvDel(c.env, 'auto:id').catch(() => {});
  await kvDel(c.env, 'tv:id').catch(() => {});
}
/** 一个文件夹的列表（3.4），和 kidFind 共用这一轮的缓存；fresh = 重新列 */
async function kidList(c, parent, fresh){
  const m = c.memo.kids || (c.memo.kids = new Map());
  const e = m.get(parent);
  if (e && !fresh) return e.list;
  const list = await pkChildren(c, parent);
  m.set(parent, { list, again: false });
  return list;
}
/** 在一个文件夹里按名字找（2.6）：一轮里同一个文件夹只列一次（16 部一起加追踪码时不用列 16 次）；
    列过但没找到（这一轮里刚挪进来的）再重新列一次，还没有就是没有 */
async function kidFind(c, parent, name){
  const m = c.memo.kids || (c.memo.kids = new Map());
  const e = m.get(parent);
  const hit = e && e.list.find(f => f.name === name);
  if (hit || (e && e.again)) return hit || null;
  const list = await pkChildren(c, parent);
  m.set(parent, { list, again: !!e });
  return list.find(f => f.name === name) || null;
}

/* ══════════════════════════════════════════════════════════════════
   状态机：每条请求一次往前走一步
   · 只许按 FLOW 走（其余跳转是程序错误，停下来等人，不会悄悄跳过一步）
   · 每一步都可以重入：中途被掐（预算、超时、VPS 重启）下一轮从同一步接着做，不重复推送 / 不重复开传输
   ══════════════════════════════════════════════════════════════════ */
const FLOW = {
  queued: ['queued', 'download'], download: ['clean', 'check', 'queued'], clean: ['ready', 'copy', 'queued'], check: ['rename', 'queued'],
  rename: ['ready', 'copy', 'queued'], ready: ['copy', 'queued'], copy: ['verify', 'ready'], verify: ['purge', 'copy'], purge: ['release'], release: [],
};
function go(r, stage, note){
  if (FLOW[r.stage] && !FLOW[r.stage].includes(stage)) throw err('状态不能从 ' + r.stage + ' 跳到 ' + stage, { bug: 1 });
  r.stage = stage; r.since = now(); r.pct = 0; r.next = now();
  r.note = note || STAGE_TEXT[stage] || '';
  r.d.errs = 0; delete r.d.errSince;
}
/** 失败（3.0：多记一个机器能读的原因码 r.d.code，控制台按它决定怎么处理；没给就按原因文字归类） */
function fail(r, why, code){
  r.d.lastStage = r.stage;
  r.d.code = FAIL_CODES.includes(code) ? code : failCode(why, r.stage);
  r.stage = 'failed'; r.since = now(); r.next = 0; r.note = why;
}
/* 3.0 原因码（控制台的「失败处理」按它走，不再拿正则猜 note）：
   nores 没资源 · pk_mismatch VPS 上 rclone 的 pikpak: 远端和这边登的不是同一个 PikPak 账号 · pk_full PikPak 空间满 · dropbox_full Dropbox 满 · auth 授权 / 登录失效 · dir_missing 文件夹找不到 ·
   pk_traffic PikPak 本月下载流量用完（3.4）· verify 两端核对对不上 · rename 改名失败 · stall 传输卡住 · vps VPS / rclone 不稳 · dep 别的依赖一直连不上 ·
   internal 内部状态出错 · other 别的 */
const FAIL_CODES = ['nores', 'pk_traffic', 'pk_mismatch', 'pk_full', 'dropbox_full', 'auth', 'dir_missing', 'verify', 'rename', 'stall', 'vps', 'dep', 'internal', 'other'];
const VPS_STAGES = new Set(['check', 'rename', 'copy', 'verify', 'purge']);
/** 原因文字 → 原因码。fail() 没给码时用；/admin/api/state、/admin/api/failed 给 3.0 以前失败的（没存码）也用它补上 */
function failCode(why, stage){
  const s = String(why || '');
  if (/^内部状态出错/.test(s)) return 'internal';
  if (PK_TRAFFIC.test(s)) return 'pk_traffic';
  if (/pikpak: 远端/.test(s)) return 'pk_mismatch';
  if (/所有规格都试过了|还没有这.{0,4}(季|部片)的(整季)?资源|索引里没有这部片/.test(s)) return 'nores';
  if (/insufficient_space|insufficient space|dropbox.{0,40}(满|full|quota|空间)/i.test(s)) return 'dropbox_full';
  if (/PikPak.{0,20}空间|空间不够|cloud storage|file_space_not_enough|storage.{0,10}(full|quota|exceed)/i.test(s)) return 'pk_full';
  if (/授权|登录不上|登录失效|验证码|captcha|unauthori[sz]ed|invalid_grant|(expired|invalid)_access_token|\b40[13]\b/i.test(s)) return 'auth';
  if (/directory not found|object not found|dir(ectory)? not found|找不到.{0,10}文件夹|文件夹.{0,6}(不见了|找不到)|doesn't exist/i.test(s)) return 'dir_missing';
  if (/对不上|不一致/.test(s)) return 'verify';
  if (/改名/.test(s) && !/作业一直丢/.test(s)) return 'rename';
  if (/没有进展|卡住/.test(s)) return 'stall';
  if (/VPS|rclone|作业一直丢|传输/.test(s) || (/依赖一天都连不上/.test(s) && VPS_STAGES.has(stage))) return 'vps';
  if (/依赖|连不上|暂时不可用|超时/.test(s)) return 'dep';
  return 'other';
}
/** 一条请求的原因码（失败的才有）：存了用存的，3.0 以前失败的按 note 补 */
const codeOf = (r) => r.stage === 'failed' ? (FAIL_CODES.includes(r.d.code) ? r.d.code : failCode(r.note, r.d.lastStage)) : '';
/** 能自己好的失败先不判死（3.0）：退避 30 分钟、60 分钟各自己再来一次（一条请求最多 LIMIT.parkMax 次，面板 / 控制台重试清零），
    日志写清楚；用完了才失败（带原因码）。reset = 清掉这一步的计数，回来时从头数 */
function park(c, r, why, code, reset){
  const n = r.d.parks || 0;
  if (n >= LIMIT.parkMax) return fail(r, why, code);
  r.d.parks = n + 1;
  if (reset) reset();
  const w = LIMIT.parkWait * 2 ** n;
  r.note = why + '：' + durText(w) + '后自己再试（第 ' + r.d.parks + ' / ' + LIMIT.parkMax + ' 次）';
  r.next = now() + w;
  return clog(c, r.id, why + '，先不判失败：' + durText(w) + '后自己再试（第 ' + r.d.parks + ' / ' + LIMIT.parkMax + ' 次）');
}
/** 这一轮里写日志：先攒着，和请求的更新一起一次写进 D1（不在一轮里的直接写） */
function clog(c, rid, msg){
  if (c.logs){ c.logs.push([rid || 0, now(), String(msg).slice(0, 500)]); return; }
  return logMsg(c.env, rid, msg);
}
/** 删不成（2.7）：预算用完、熔断、PikPak 那头抖了、登录在冷却 → 往上抛，这一条原地不动，下一轮再走到这儿再删（drop 可以重做）；
    别的错（任务 / 文件早就没了、没填 PikPak）当删完了 */
const mustWait = (e) => !!(e.budget || e.switching || e.circuit || e.cool || e.traffic || transientErr(e));
const keepTrying = (e) => { if (mustWait(e)) throw e; };
/** 当前规格不行了：删掉 PikPak 上的任务和文件（清洗挑剩的原文件夹也删），记下试过，回到 ① 推下一个。
    2.7：以前删失败一律吞掉（预算用完也吞），任务接着在云下载、文件留在 PikPak 没人管；「放弃」的日志放在删完以后，重做时不重复记 */
async function drop(c, r, why){
  if (r.d.task) await pkDelTasks(c, [r.d.task], true).catch(keepTrying);
  if (r.d.file) await pkTrash(c, [r.d.file]).catch(keepTrying);
  if (r.d.junk) await pkTrash(c, [r.d.junk]).catch(keepTrying);
  await clog(c, r.id, '放弃 ' + ((r.d.cur && r.d.cur.t) || '这个规格') + '：' + why);
  if (r.d.cur && r.d.cur.tid != null) r.d.tried = [...new Set([...(r.d.tried || []), r.d.cur.tid])];
  forget(r);
  go(r, 'queued', why + '，换下一个规格');
}
/** 这个规格在 PikPak / 传输上的一切都忘掉（试过哪些不动）。2.6 起 ready 那一步能换规格，追踪码（tag）也得忘掉，下一个规格重新加 */
const DROP_KEYS = ['cur', 'task', 'file', 'fname', 'fkind', 'item', 'kind', 'job', 'newname', 'pmax', 'pat', 'org', 'check',
                   'busySince', 'ctries', 'rtries', 'lost', 'cb', 'cbAt', 'rb', 'rbAt', 'wait', 'vbad', 'vtries', 'fromPk', 'batch', 'sub', 'tag', 'rode',
                   'junk', 'orgN', 'cretry', 'rre', 'b404', 'webTried', 'headFix', 'crawl', 'restUntil',
                   'pkt', 'burn', 'burnN', 'ext', 'acct', 'jtot', 'swapped', 'cutN', 'webBad', 'pt'];
function forget(r){ for (const k of DROP_KEYS) delete r.d[k]; r.bat = 0; }
/** 资源位：PikPak 同时云下载几个、VPS 同时传几个（面板里可调）。满了就排队等，不算出错。
    批量传输在跑（2.6）：它一个作业就占着 VPS，单个传输一律等它传完（16 路并行已经把 rclone 的内存用到头了） */
function slotFree(c, kind, cost){
  const s = c.slots && c.slots[kind];
  /* 3.1：批量在传时不再一律等它传完 —— 共用并行预算里空得出这一个要的路数（文件 1 路、文件夹 4 路），VPS 同时传输也没满，就开。
     没有批量在传时也看预算（统筹复查）：不然面板把 VPS 同时传输调到 8，8 个文件夹 × 4 路 = 32 路，超过 rclone 的内存 */
  /* 3.1.2（审查）：要的路数封顶到 B —— 面板把并行传输调到 4 以下（内存紧时会这么做）时，文件夹补传要 4 路永远凑不出来、一直排队 */
  if (kind === 'vps' && c.slots && c.memo){
    const g = budget(c);
    return (!s || s.used < s.max) && g.free >= Math.min(cost || LIMIT.dirCost, g.B);
  }
  return !s || s.used < s.max;
}
/* ── 3.1 共用并行预算 ──
   用户实测（批量 #19）：rclone 往 Dropbox 一个文件最快约 5 MB/s，一批要「最大那个文件 ÷ 5 MB/s」（80 GB 的 REMUX 约 4.4 小时）；
   以前严格轮流（批量 → 单个补传 → 下一批），每一段都卡在自己最大的那个文件上，16 路的 VPS 大部分时间只跑 2 路。
   现在所有传输共用一个预算 B = 面板的 xfers（默认 16；内存出事时调低它）：
   · 在 copy、有作业的批量各占 inflight（实时进度新鲜、CheckFirst 核完了（done ≥ 1）时 = 还在传的文件数，最多它开批时的 xf；不然按 xf 算）
   · 在跑的单个传输各占 cost（文件 1、文件夹 4）
   · 单个传输：批量在传时空得出它的 cost 就开（slotFree）；一批收尾空出 relayFree（8）路以上、没有排队的单个传输，下一批接着开（batchGate），
     transfers = min(B, 空出的)；同时最多 2 批。什么都没在跑时空出的 = B，和以前一样 */
const budgetOf = (cfg) => clamp(cfg.xfers || CFG_DEF.xfers, 1, 16);
/** 这一批开作业时给的 transfers（3.1 的 xf；2.6–3.0 开的批次只记了 xfers；都没有按现在的 B） */
const xfOf = (c, b) => clamp(b.d.xf || b.d.xfers || budgetOf(c.cfg), 1, 16);
const liveFresh = (b, t) => !!(b.d.live && t - (Number(b.d.live.at) || 0) < LIMIT.liveFresh);
/** 在占着 VPS 的批量：在 copy、有作业（或者 910 说在传、作业号还没接上） */
const holdsVps = (b) => b.stage === 'copy' && !b.ended && !!(b.d.job || b.d.running);
/** 3.3.3：这一批的作业列完了没有（rclone 一边列一边排队，列完以前 totalTransfers 偏小）：传完过一个文件，或者作业开了 listSettle 以上。
    以前只认「传完过一个」：重开的作业只剩一两个大文件时一直不认，按 xf（8 路）算它占着，下一批接不上 */
const listed = (b, l, t) => Number(l.done) >= 1 || (Number(b.d.jobAt) > 0 && t - Number(b.d.jobAt) >= LIMIT.listSettle);
/** 这一批现在占几路 */
function inflight(c, b, t){
  const xf = xfOf(c, b), l = b.d.live;
  if (liveFresh(b, t) && Number(l.files) > 0 && listed(b, l, t)) return clamp(l.files - l.done, 0, xf);
  return xf;
}
/** 3.3.3 拖尾：作业列完了、只剩 tailFiles 个以内的文件、按这会儿的速度还要 tailEta 以上，而且这一批不只这几部（拆出去才有用） */
function tailSlow(b, l, t){
  if (!(Number(l.files) > 0) || !listed(b, l, t)) return 0;
  const left = l.files - l.done;
  if (left < 1 || left > LIMIT.tailFiles || (b.items || []).length <= left) return 0;
  const rem = Math.max(0, (Number(l.total) || 0) - (Number(l.bytes) || 0));
  const secs = rem / Math.max(Number(l.speed) || 0, 1);
  return secs * 1000 > LIMIT.tailEta ? secs : 0;
}
/* ── 3.3 多个 Dropbox（传输 915 起 ping 的 caps 有 'dst'、dsts 主目标在第一个；copy / batch-copy / verify / batch-verify / exists 收 dst；917 起有 drop）──
   用户 2026-12-19：「允许设置多个 dropbox 以提供更多空间」「仅传输」；「剧集应该跟随文件夹，容量不足的时候应该整组切换到另外一个 dropbox，
   不允许分离，不然后续人工不好整理」；「使用 dropbox 备用空间时通知我：已经使用备用空间未合并请确认人工合并完成」
   · 主 Dropbox 优先：按 dsts 的顺序（主的在前，备用的按传输设置里填的顺序）挑第一个装得下的（3.2 挑剩得最多的，会把主的空着、往备用里塞）
   · 一组 = 一部剧在流水线上的所有季（src = tv、同一个 tmdb；电影一部一组）：一组一个目标；挑的时候按整组的大小（还在下载的季也算进去）
   · 同一组已经有季定了目标、在传：新来的跟着它；它装不下了 → 整组没落地的一起换到下一个装得下的（在传的停掉、整个文件夹重传过去，
     旧的那半份等新的那份核对一致了再删：r.d.drops，传输只删带追踪码的）
   · 同一组有季已经落在备用里（核对一致、还没点「合并完成」）：就放那儿；那儿装不下 = 等（不分开放），面板 / 控制台写清楚
   · 传到一半 Dropbox 满了（insufficient_space）：同上——整组换；换不了就等它腾出空间（不算出错次数）
   · 每 10 分钟问一次各目标剩多少（/api/link/about 的 dropboxes，存 tj_kv 的 tf:space）；减掉还没落地的（定了目标的按目标，没定的按组的目标）
   · 用了备用空间的：state.spare 列着（落地了还没合并的、还在往里传的），控制台据此提醒；/admin/api/spare 记「人工合并完成」
   · 传输不认 dst（老版本）、只配了一个目标：什么都不带，和 3.1 一样；配了多个但还不知道各剩多少：先等，问到了再挑 */
const withDst = (r, o) => r.d.dst ? { ...o, dst: r.d.dst } : o;
/** 预计多大：下载时记下的字节数（剧集是核对整季时传输数出来的），没有就按版本表的 MB */
const estBytes = (r) => Number(r.d.bytes) || (r.d.cur && Number(r.d.cur.mb) ? Number(r.d.cur.mb) * 1048576 : 0);
const LANDED = new Set(['purge', 'release', 'done']);          // 核对一致了：字节已经在那个 Dropbox 里
const groupKey = (x) => x.src === 'tv' ? 'tv:' + x.tmdb : 'r:' + x.id;
/** 3.4：Dropbox 那边授权的问题（不是 PikPak 的） */
const DBX_AUTH = /OAuth 2 access token|entire Dropbox Business team|(expired|invalid)_access_token|invalid_grant/i;
const SPACE_ERR = /insufficient_space|insufficient space|over_quota|storage quota|dropbox.{0,40}(满|full|quota|空间)/i;
/* 3.3.1：从 PikPak 下载被它的风控拦了（rclone 原生 pikpak：captcha_invalid、unauthenticated / please re-login）——
   机器自己过不了人机验证；重登只会更像机器人。等你用这个账号在 PikPak 的 App / 网页登录一次过验证 */
const PK_VERIFY = /captcha_invalid|captcha_required|verification code is invalid|unauthenticated|please re-?login/i;
/** 3.3.3：走原生接口的补传现在能不能开。pk:verify 记着（被拦过、还没有成功过）：被拦以后 pkProbeGap 内都不开；
    之后已经有一部走原生接口在传（在试）就等着，没有就放这一部去试。回不能开的原因（空 = 能开） */
async function pkHold(c, t){
  if (c.memo.pkv === undefined) c.memo.pkv = await kvGet(c.env, 'pk:verify').catch(() => null);
  const v = c.memo.pkv;
  if (!(v && v.at)) return '';
  const wait = Number(v.at) + LIMIT.pkProbeGap - t;
  if (wait > 0) return 'PikPak 要人机验证：' + Math.ceil(wait / MIN) + ' 分钟后先让一部去试，过了再传这一部';
  if (c.slots && c.slots.native > 0) return 'PikPak 要人机验证：正在让另一部去试，过了再传这一部';
  return '';
}
/** 3.3.11：记下「PikPak 要人机验证」（被拦的时间 at = 现在）。since = 连着被拦从什么时候开始（已经记着的接着用；
    3.3.11 以前记的没有 since，用它的 at），控制台按它决定要不要叫人 */
async function pkMark(c, t, err, rid, more){
  if (c.memo.pkv === undefined) c.memo.pkv = await kvGet(c.env, 'pk:verify').catch(() => null);
  const v = c.memo.pkv;
  c.memo.pkv = { at: t, since: (v && Number(v.since || v.at)) || t, err: String(err || (v && v.err) || '').slice(0, 200), rid, ...(more || {}) };
  await kvPut(c.env, 'pk:verify', c.memo.pkv).catch(() => {});
}
/** 3.3.11：「要人机验证」的记号还挂着、被拦（或上一次探）过去 pkProbeGap 了、没有走原生接口的在传：自己探一次原生接口
    （传输 920 的 pikpak-probe：从一部还在 PikPak 上的里挑最小的文件，读最多 2 MB 到内存，不落盘、不写 Dropbox）。
    以前只有走原生接口的补传传成功一次才清；被拦过的都改走了 WebDAV，没有要走原生的就一直挂着，控制台一直提示。
    读到了 = 恢复了：清掉（控制台的提示跟着收）；还拦着 = 被拦的时间记成现在（走原生的再等 pkProbeGap）；没探成 = 下次再来 */
async function pkProbe(c){
  if (c.memo.pkv === undefined) c.memo.pkv = await kvGet(c.env, 'pk:verify').catch(() => null);
  const v = c.memo.pkv, t = now();
  if (!(v && v.at) || await pkTraffic(c)) return '';         // 3.4：流量用完了：探了也是报流量，等它恢复
  if (t - Number(v.at) < LIMIT.pkProbeGap || t - (Number(v.probeAt) || 0) < LIMIT.pkProbeGap) return '';
  if (c.slots && c.slots.native > 0) return '';            // 走原生接口的在传：它自己就是在试（传成功了清，被拦了记）
  if (depOpenUntil(c, 'vps') || c.n > c.max - 4) return '';
  if (!(await tfCaps(c)).probe) return '';                  // 传输 920 以前没有这个接口：照旧等走原生接口的那一部
  const rows = ((await (await db(c.env)).prepare("SELECT * FROM tj_req WHERE stage IN ('copy', 'verify') ORDER BY next ASC LIMIT 30").all()).results || []).map(rowOf);
  const r = rows.find(x => x.d.item && x.d.kind);
  if (!r) return '';
  let j;
  try { j = await tf(c, 'pikpak-probe', withSub(r, { item: r.d.item, kind: r.d.kind }), 60000); }
  catch (e){
    if (e.budget) throw e;
    if (e.switching) return '';
    c.memo.pkv = { ...v, probeAt: t, probeErr: String(e.message || '').slice(0, 160) };
    await kvPut(c.env, 'pk:verify', c.memo.pkv).catch(() => {});
    return 'error';
  }
  const since = Number(v.since || v.at);
  if (j.ok){
    c.memo.pkv = null;
    await kvPut(c.env, 'pk:verify', null).catch(() => {});
    await clog(c, 0, 'PikPak 原生接口自检：能下载了（读到 ' + Math.round((Number(j.bytes) || 0) / 1024) + ' KB），收掉「要人机验证」（被拦了约 ' + Math.max(1, Math.round((t - since) / MIN)) + ' 分钟）');
    return 'ok';
  }
  if (j.verify){
    await pkMark(c, t, j.error, r.id, { probeAt: t });
    await clog(c, 0, 'PikPak 原生接口自检：还要人机验证（已经 ' + Math.max(1, Math.round((t - since) / MIN)) + ' 分钟），30 分钟后再探');
    return 'verify';
  }
  if (PK_TRAFFIC.test(String(j.error || ''))) await pkTrafficMark(c, j.error, 'rclone');      // 3.4
  c.memo.pkv = { ...v, probeAt: t, probeErr: String(j.error || '没探成').slice(0, 160) };
  await kvPut(c.env, 'pk:verify', c.memo.pkv).catch(() => {});
  return 'error';
}
/** 北京时间的「时:分」（面板上的说明用） */
const bjt = (t) => new Date(Number(t) + 8 * HOUR).toISOString().slice(11, 16);
/** 3.3.11：PikPak 给这个文件限速了：停掉，歇一阵（4 → 8 → 16 → 24 小时）再传，换另一个来源（原生接口 ↔ WebDAV）。
    不算出错次数；歇着的没有作业，不占传输路数，也不算「排队的单个传输」（不挡开批） */
async function crawlRest(c, r, t, s, sp){
  await stopJob(c, r.d.job);
  burned(r, s.bytes);
  r.d.job = 0;
  r.d.crawl = (r.d.crawl || 0) + 1;
  r.d.restUntil = t + Math.min(LIMIT.crawlRest * 2 ** (r.d.crawl - 1), LIMIT.crawlRestMax);
  const was = r.d.fromPk ? '原生接口' : 'WebDAV';
  /* 换另一个来源：原生接口 → WebDAV（按大小认）；WebDAV → 原生接口（还在等人机验证的话，到时候按 3.3.4 照旧先走 WebDAV） */
  if (isSlow(c, r.d.fromPk ? 'webdav' : 'native')){}      // 3.5.2：另一个整个都慢：不换过去
  else if (r.d.fromPk){ r.d.fromPk = 0; r.d.webTried = 1; } else { r.d.fromPk = 1; delete r.d.webTried; }
  const left = (s.total - s.bytes) / Math.max(sp, 1) / 3600;
  const eta = left >= 48 ? (left / 24).toFixed(1) + ' 天' : Math.round(left) + ' 小时';
  r.d.wait = 'crawl';
  r.note = 'PikPak 给这个文件限速了（' + was + ' ' + (sp / 1048576).toFixed(2) + ' MB/s，照这样还要 ' + eta + '）：歇到 ' + bjt(r.d.restUntil) +
           ' 再从' + (r.d.fromPk ? '原生接口' : ' WebDAV ') + '传，歇着不占传输路数';
  await clog(c, r.id, '传输太慢（' + was + ' ' + (sp / 1048576).toFixed(2) + ' MB/s，还剩 ' + gb(s.total - s.bytes) + '，照这样要 ' + eta + '）：PikPak 给这个文件限速了，停掉，第 ' +
                      r.d.crawl + ' 次歇到 ' + bjt(r.d.restUntil) + '，到时候改走' + (r.d.fromPk ? '原生接口' : ' WebDAV') + '（不算出错）');
  r.next = r.d.restUntil;
}
/* ══════════════════════════════════════════════════════════════════
   3.4 PikPak 本月下载流量用完、额度、空间
   · pk:traffic = { at 最近一次看到, since 从什么时候开始, used / limit（字节，0 = 没报）, src 谁报的（pikpak 接口 / rclone）, err 原文,
                    n 探过几次, nextAt 下一次探, probeAt 上一次探, web WebDAV 也被拦的时刻, resetAt }；off = 恢复的时刻（留着算间隔）
   · pk:quota = 额度接口问到的；pk:space = 剩多少空间
   ══════════════════════════════════════════════════════════════════ */
const PK_TRAFFIC = /monthly_download_size|downstream traffic [\d.]+ ?[kmgtp]?i?b? has exceeded|本月下载流量用完/i;
/** 「Downstream Traffic 8.67 T has exceeded the limit 4 T」→ { used, limit }（字节；没写就是 0） */
function trafficNums(text){
  const m = /Downstream Traffic ([\d.]+) ?([KMGTP]?)i?B? has exceeded the limit ([\d.]+) ?([KMGTP]?)/i.exec(String(text || ''));
  const b = (n, u) => Math.round(Number(n) * 1024 ** ' KMGTP'.indexOf((u || ' ').toUpperCase())) || 0;
  return m ? { used: b(m[1], m[2]), limit: b(m[3], m[4]) } : { used: 0, limit: 0 };
}
const tb = (n) => String(Math.round(Number(n) / 1099511627776 * 100) / 100);
const trafficText = (v) => 'PikPak 本月下载流量用完了' + (v && v.used && v.limit ? '（' + tb(v.used) + ' / ' + tb(v.limit) + ' TB）' : '') + '，恢复以后自己接着传';
const extGap = (n) => LIMIT.extGap[Math.min(Math.max(0, n | 0), LIMIT.extGap.length - 1)];
/** 流量用完的记号（没用完 = null），一轮只读一次 */
async function pkTraffic(c){
  if (c.memo.pkt === undefined) c.memo.pkt = await kvGet(c.env, 'pk:traffic').catch(() => null);
  const v = c.memo.pkt;
  return v && v.at && !v.off ? v : null;
}
async function trafficSave(c, v){ c.memo.pkt = v; await kvPut(c.env, 'pk:traffic', v).catch(() => {}); }
/** 看到「流量用完」：记下来（已经记着的只更新数字）。web = 走 WebDAV 的也报了这个 */
async function pkTrafficMark(c, text, src, web){
  const t = now(), cur = await pkTraffic(c), was = c.memo.pkt, num = trafficNums(text);
  const patch = { at: t, src, ...(num.used ? num : {}), ...(web ? { web: t } : {}),
                  err: String(text || '').replace(/\s+/g, ' ').slice(0, 600) };
  if (cur){
    /* 同一轮里十几部都报一遍：数字没变、刚记过，不重复写 */
    if (t - cur.at < 5 * MIN && !web && (!num.used || num.used === cur.used)) return;
    return trafficSave(c, { ...cur, ...patch });
  }
  /* 3.4.3：还在分批放行就又报了：停止放行，剩下的照旧等，间隔接着往上数 */
  const rel = await kvGet(c.env, 'pk:rel').catch(() => null);
  const again = was && was.off && (t - was.off < LIMIT.trafficAgain || rel);     // 刚探着好了又报：间隔接着往上数，不从头来
  const n = again ? was.n || 0 : 0;
  const first = again ? 0 : await trafficStamp(c, (was && was.off) || 0);
  await trafficSave(c, { used: 0, limit: 0, since: again ? was.since : first || t, n, nextAt: t + extGap(n), probeAt: 0, web: 0, resetAt: 0, ...patch });
  if (rel){
    await kvDel(c.env, 'pk:rel'); c.memo.rel = null;
    await (await db(c.env)).prepare(`UPDATE tj_req SET data = json_set(data, '$.wait', 'pktraffic'), note = ? WHERE stage IN ('ready', 'copy') AND json_valid(data) AND json_extract(data, '$.wait') = 'release'`)
      .bind(trafficText(c.memo.pkt)).run();
  }
  await clog(c, 0, trafficText(c.memo.pkt) + '：不开新的传输（不算出错、不换规格），推送、云下载、清洗照常；' + durText(extGap(n)) + '后开始探');
}
/** 因为流量用完被判失败的（14 天内）：原因码改成 pk_traffic，恢复以后放回去（revive）。note 里有就认；note 没有的看失败前 3 小时的日志。
    日志只整张扫一遍（没有 rid 索引），记号刚立起来、刚恢复的时候各一次。回日志里最早看到的时刻 */
async function trafficStamp(c, from0){
  try {
    const d = await db(c.env);
    const seen = (await d.prepare(`SELECT rid, MIN(at) AS a, MAX(at) AS b FROM tj_log
        WHERE at > ? AND (msg LIKE '%monthly_download_size%' OR msg LIKE '%Downstream Traffic%has exceeded%') GROUP BY rid`).bind(from0 || 0).all()).results || [];
    const by = new Map(seen.map(x => [x.rid, x]));
    const rows = ((await d.prepare("SELECT * FROM tj_req INDEXED BY tj_req_stage WHERE stage = 'failed' AND since >= ?")
      .bind(now() - LIMIT.failedDays * DAY).all()).results || []).map(rowOf);
    const stmts = [];
    for (const r of rows){
      const l = by.get(r.id);
      if (r.d.code === 'pk_traffic' || r.d.lastStage === 'queued') continue;
      if (!PK_TRAFFIC.test(r.note || '') && !(l && l.b <= r.since + MIN && l.b >= r.since - 3 * HOUR)) continue;
      r.d.code = 'pk_traffic';
      stmts.push(d.prepare('UPDATE tj_req SET data = ?, rev = rev + 1 WHERE id = ? AND rev = ?').bind(JSON.stringify(r.d), r.id, r.rev));
    }
    if (stmts.length) await d.batch(stmts);
    const from = Math.min(...seen.map(x => x.a), Infinity);
    return from < Infinity && now() - from < 31 * DAY ? from : 0;
  } catch (e){ console.error('找因为流量失败的：', e && e.message); return 0; }
}
/* ── 3.5.2 一整个来源变慢 ──
   pk:slow = { webdav: 0 | { since }, native: 0 | { since }, obs: [[时刻, 来源, 哪个文件, 字节 / 秒]], fast: { 来源: 上一次见到快的时刻 }, ask: 要核一下的来源, until, why, nextAt, probeAt, tryId }
   限额的比例、原生接口算不算在内官方没说清，所以只看量出来的速度，不按用了多少算 */
const srcOf = (fromPk) => fromPk ? 'native' : 'webdav';
const SRC_NAME = { webdav: 'WebDAV', native: '原生接口' };
const nextMonth = (t) => { const d = new Date(t); return Date.UTC(d.getUTCFullYear(), d.getUTCMonth() + 1, 1); };
const slowSave = (c) => kvPut(c.env, 'pk:slow', c.memo.slow).catch(() => {});
async function slowLoad(c){
  if (c.memo.slow === undefined) c.memo.slow = (await kvGet(c.env, 'pk:slow').catch(() => null)) || {};
  return c.memo.slow;
}
const isSlow = (c, src) => !!(c.memo.slow && c.memo.slow[src]);
const allSlow = (c) => isSlow(c, 'webdav') && isSlow(c, 'native');
const slowText = () => 'PikPak 下载太慢（像是这个月的限额到了），先停着，每天试一次，快了自己接着传';
/** 看一眼在传的有多快。files = 还有几个文件在传；p = [上一次看的时刻, 字节]（至少 8 分钟前的）。回这会儿每个文件多快（-1 = 还说不准） */
async function slowSee(c, src, key, files, p, bytes, left, at){
  const t = now();
  if (!p || t - p[0] < 8 * MIN || t - at < LIMIT.srcSee || left < 100 * 1048576) return -1;
  const per = Math.max(0, bytes - p[1]) / ((t - p[0]) / 1000) / Math.max(1, files), v = await slowLoad(c);
  if (per >= LIMIT.srcFast){
    const had = (v.obs || []).some(o => o[1] === src) || v[src];
    if (had || t - ((v.fast || {})[src] || 0) > HOUR){
      v.obs = (v.obs || []).filter(o => o[1] !== src); v.fast = { ...(v.fast || {}), [src]: t };
      if (v[src]) await slowClear(c, src, '在传的又快了（' + (per / 1048576).toFixed(1) + ' MB/s）'); else await slowSave(c);
    }
  } else if (per < LIMIT.srcSlow && !v[src] && !(t - (v.other || 0) < DAY)){
    const keys = Array.from({ length: clamp(files, 1, 3) }, (_, i) => key + '#' + i), old = (v.obs || []).filter(o => t - o[0] < DAY && !(o[1] === src && keys.includes(o[2])));
    const fresh = keys.some(k => !(v.obs || []).some(o => o[1] === src && o[2] === k));
    v.obs = old.concat(keys.map(k => [t, src, k, Math.round(per)])).slice(-40);
    const n = v.obs.filter(o => o[1] === src).length;
    if (n >= 3 || n >= 2 && t - ((v.fast || {})[src] || 0) > 6 * HOUR) v.ask = src;
    if (fresh || v.ask) await slowSave(c);
  }
  return per;
}
/** 原生接口这会儿快不快：pikpak-probe 读 2 MB，自己掐表（限到 100 KB/s 的要 10 秒以上才读得到 1 MB）。回 'fast' / 'slow' / ''（说不准） */
async function slowProbe(c){
  if (depOpenUntil(c, 'vps') || c.n > c.max - 4 || !(await tfCaps(c)).probe) return '';
  const rows = ((await (await db(c.env)).prepare("SELECT * FROM tj_req WHERE stage IN ('ready', 'copy', 'verify') ORDER BY id DESC LIMIT 60").all()).results || []).map(rowOf)
    .filter(r => r.d.item && r.d.kind && !acctMoved(c, r)).sort((a, b) => (b.d.kind === 'file') - (a.d.kind === 'file'));      // 单个大文件的先：文件夹会挑最小的，太小掐不准
  if (!rows.length) return '';
  const t = now();
  let j;
  try { j = await tf(c, 'pikpak-probe', withSub(rows[0], { item: rows[0].d.item, kind: rows[0].d.kind }), 60000); }
  catch (e){ if (e.budget) throw e; return ''; }
  if (PK_TRAFFIC.test(String(j.error || ''))){ await pkTrafficMark(c, j.error, 'rclone'); return ''; }
  const ms = now() - t, b = Number(j.bytes) || 0;
  return !j.ok ? '' : ms < 8000 && b >= 1048576 ? 'fast' : ms >= 10000 && b < 2.1e6 ? 'slow' : '';
}
async function slowMark(c, src, why){
  const v = await slowLoad(c), t = now();
  if (v[src]) return;
  v[src] = { since: t }; v.until = nextMonth(t); v.why = why; v.nextAt = t + LIMIT.srcTry; v.obs = (v.obs || []).filter(o => o[1] !== src);
  await slowSave(c);
  if (allSlow(c)){
    await kvDel(c.env, 'pk:rel'); c.memo.rel = null;
    await (await db(c.env)).prepare(`UPDATE tj_req SET data = json_set(data, '$.wait', 'pkslow'), note = ? WHERE stage IN ('ready', 'copy') AND json_valid(data) AND json_extract(data, '$.wait') = 'release'`).bind(slowText()).run();
  } else await (await db(c.env)).prepare(`UPDATE tj_req SET next = ?, data = json_remove(data, '$.restUntil') WHERE stage = 'copy' AND json_valid(data) AND json_extract(data, '$.wait') = 'crawl'`).bind(t).run();      // 限速歇着的不用歇了：换个来源就快
  await clog(c, 0, '来源变慢：' + SRC_NAME[src] + ' ' + why + '。' + (allSlow(c) ? '两个来源都慢：先停着，每天试一次' : '新的都改走' + SRC_NAME[src === 'webdav' ? 'native' : 'webdav']) + '，最迟下月 1 日重新算');
}
/** 这个来源好了（src = 'all'：两个都不算了）。之前两个都慢、停着的：分批放行 */
async function slowClear(c, src, why){
  const v = await slowLoad(c), was = allSlow(c);
  if (!v.webdav && !v.native) return;
  if (src === 'all'){ v.webdav = 0; v.native = 0; } else v[src] = 0;
  v.obs = []; delete v.ask; delete v.tryId;
  await slowSave(c);
  await clog(c, 0, '来源不慢了：' + (src === 'all' ? '两个都重新算' : SRC_NAME[src]) + '（' + why + '）');
  if (was){ await flush(c); await relStart(c.env, 'slow', true); }
}
/** 每轮末尾：到了下月 1 日作废；量出来慢的核一下再记；两个都慢的每天试一次（先 0 成本的 pikpak-probe，还慢就放最小的一部走 WebDAV 去试） */
async function slowStep(c){
  const v = await slowLoad(c), t = now();
  if (await pkTraffic(c)) return;                          // 流量用完：本来就停着
  if ((v.webdav || v.native) && t >= v.until) return slowClear(c, 'all', '到下个月了');
  if (v.ask){
    const src = v.ask, ob = (v.obs || []).filter(o => o[1] === src), sp = Math.max(0, ...ob.map(o => o[3]));
    const why = '一天里 ' + new Set(ob.map(o => o[2])).size + ' 个文件都不到 ' + Math.max(1, Math.round(sp / 1024)) + ' KB/s';
    const k = await slowProbe(c);
    delete v.ask;
    if (src === 'native' && k === 'fast'){
      /* 原生接口读得快、传着却慢：慢在 VPS 往 Dropbox 那一段，换来源没用；WebDAV 的记号也多半冤枉 */
      v.other = t; v.obs = []; const w = v.webdav; v.webdav = 0;
      await slowSave(c);
      return clog(c, 0, '传得慢，但是 PikPak 原生接口读得快：慢在 VPS / Dropbox 那头，不换来源' + (w ? '，收掉 WebDAV 变慢的记号' : ''));
    }
    await slowMark(c, src, why);
    if (src === 'webdav' && k === 'slow') await slowMark(c, 'native', '读 2 MB 要 10 秒以上');
    return;
  }
  if (!v.native || t < (v.nextAt || 0)) return;
  v.nextAt = t + LIMIT.srcTry; v.probeAt = t;
  if (await slowProbe(c) === 'fast'){ await slowSave(c); return slowClear(c, 'native', '试着读了一下，快了'); }
  if (allSlow(c)){
    const rows = ((await (await db(c.env)).prepare("SELECT * FROM tj_req WHERE stage = 'copy' AND bat = 0 AND json_valid(data) AND COALESCE(json_extract(data, '$.job'), 0) = 0 LIMIT 100").all()).results || []).map(rowOf)
      .concat(((await (await db(c.env)).prepare("SELECT * FROM tj_req WHERE stage = 'ready' LIMIT 200").all()).results || []).map(rowOf)).filter(r => relWaits(r) && !acctMoved(c, r) && r.d.tag !== undefined && estBytes(r) > 300 * 1048576);
    const r = rows.sort((a, b) => estBytes(a) - estBytes(b))[0];
    if (r){
      v.tryId = r.id;
      if (r.stage === 'ready') go(r, 'copy', '试一下来源快了没有');
      delete r.d.wait; r.d.fromPk = 0; r.d.webTried = 1; r.next = t;
      c.pending.push(r);
      await clog(c, r.id, '拿这一部去试 WebDAV 快了没有');
    }
  }
  await slowSave(c);
}
/** 开传输之前定来源：想走的那个慢、另一个不慢就换。回 false = 要等（两个都慢；只剩的那个这会儿走不了） */
async function slowPick(c, r){
  const v = await slowLoad(c);
  if (allSlow(c)) return v.tryId === r.id;
  if (isSlow(c, 'webdav') && !r.d.fromPk){ r.d.fromPk = 1; r.d.redo = 1; await clog(c, r.id, 'WebDAV 这阵子慢，改走原生接口（已经传过去的按大小认）'); }
  else if (isSlow(c, 'native') && r.d.fromPk && !r.d.webBad){ r.d.fromPk = 0; r.d.webTried = 1; await clog(c, r.id, '原生接口这阵子慢，改走 WebDAV（已经传过去的按大小认）'); }
  return true;
}
/** 在传的这个来源慢了：'switch' = 停掉换另一个，'hold' = 停掉等着，'' = 接着传（没慢、快传完了） */
function slowAct(c, src, per, left){
  if (per < 0 || per >= LIMIT.srcSlow || !isSlow(c, src) || left / Math.max(per, 1) < 3600) return '';
  return allSlow(c) ? 'hold' : 'switch';
}
/** 这一条（不给 = 批量）现在能不能传：回不能传的原因，空 = 能。
    overTraffic = 'webdav'：走 WebDAV 的照传；要走原生接口的先改走 WebDAV 试一次，WebDAV 也打不开的等恢复 */
async function trafficHold(c, r){
  const v = await pkTraffic(c);
  if (!v){ await slowLoad(c); return allSlow(c) && !(r && r.id && c.memo.slow.tryId === r.id) ? slowText() : ''; }      // 3.5.2
  if (c.cfg.overTraffic === 'webdav' && !v.web){
    if (!r || !r.d.fromPk) return '';
    if (!r.d.webTried){
      r.d.webTried = 1; r.d.fromPk = 0;
      await clog(c, r.id, '原生接口的下载流量用完了：改走 WebDAV 传（已经传过去的按大小认，不重传）');
      return '';
    }
  }
  return trafficText(v);
}
const holdText = (c) => '传输先停着：' + c.cfg.copyHold.why;
function trafficWait(c, r){
  const over = c.memo.pkt && c.memo.pkt.at && !c.memo.pkt.off;
  r.d.wait = over ? 'pktraffic' : 'pkslow';
  r.note = over ? trafficText(c.memo.pkt) : slowText();
  r.next = now() + LIMIT.trafficPark;
}
/* ── 3.4.3 分批放行：流量刚恢复 / 刚换账号，几十部一起开传会压垮 VPS（1 核 1 GB），也可能一下又把流量用完 ──
   pk:rel = { at, why: 'traffic' | 'acct', phase: 'probe' | 'few' | 'open', since 这一档从什么时候开始 }。
   管的是「新开的传输」：没进批量的单个传输（copy、没作业）、等待凑批的（ready）。在等空间、限速歇着、等人机验证这些的不排，免得占着名额 */
const REL_OUT = new Set(['space', 'crawl', 'burn', 'auth', 'pkverify', 'copyhold']);
const relWaits = (r) => (r.stage === 'ready' || r.stage === 'copy' && !r.d.job && !r.d.batch) && !!r.d.item && !REL_OUT.has(r.d.wait) && !(r.d.restUntil > now());
const byUser = (r) => (r.users || []).some(u => u && u !== 'admin');
/** 先后：有人请求的 → 小的（不知道多大的当 20 GB）→ 先来的 */
const relSort = (rows) => rows.sort((a, b) => byUser(b) - byUser(a) || (estBytes(a) || 20 * 1073741824) - (estBytes(b) || 20 * 1073741824) || (a.created || 0) - (b.created || 0) || a.id - b.id);
/** 这一档最多在传几部。fresh = 放行以后开的：从最早的那部开传算起，每 15 分钟没动静多放一部（还没开传的不算时间：重推、下载可能要几个小时） */
const relAt = (r) => Number(r.d.job ? r.d.cstart : r.since) || 0;
function relCap(rel, cfg, fresh){
  if (rel.phase === 'open') return budgetOf(cfg);
  const t0 = fresh.length ? Math.max(rel.since, Math.min(...fresh.map(relAt))) : now();
  return Math.min(1 + LIMIT.relFew, budgetOf(cfg), (rel.phase === 'few' ? 1 + LIMIT.relFew : 1) + Math.floor((now() - t0) / LIMIT.relNudge));
}
/** 立起来：等流量的改成等放行，旧账号上的叫醒；wake = 原来在等流量 */
async function relStart(env, why, wake){
  const t = now(), d = await db(env);
  await kvPut(env, 'pk:rel', { at: t, why, phase: 'probe', since: t });
  await d.prepare(`UPDATE tj_req SET next = ?, data = CASE WHEN stage IN ('ready', 'copy') THEN json_set(data, '$.wait', 'release') ELSE data END,
      note = CASE WHEN stage IN ('ready', 'copy') THEN ? ELSE note END
      WHERE stage IN ('clean', 'check', 'rename', 'ready', 'copy', 'verify', 'download') AND json_valid(data) AND json_extract(data, '$.wait') IN ('pktraffic', 'pkslow')`)
    .bind(t, relText(why)).run();
  if (why === 'acct') await d.prepare(`UPDATE tj_req SET next = ? WHERE stage IN ('download', 'clean', 'check', 'rename', 'ready', 'copy') AND bat = 0`).bind(t).run();
}
const relText = (why, ahead) => (why === 'acct' ? '换了 PikPak 账号' : why === 'slow' ? 'PikPak 下载又快了' : 'PikPak 流量恢复了') + '，排队放行' + (ahead == null ? '' : ahead > 0 ? '：前面还有 ' + ahead + ' 部' : '：下一个就是它');
/** 每轮开头读一次：在放行的话把排队的、在传的数出来；轮到的单个传输叫醒（ready 的由凑批那一步挑） */
async function relLoad(c){
  const rel = await kvGet(c.env, 'pk:rel').catch(() => null);
  c.memo.rel = null;
  await slowLoad(c);
  if (!rel || !rel.at || await pkTraffic(c) || allSlow(c)) return;
  const d = await db(c.env);
  const rows = ((await d.prepare(`SELECT * FROM tj_req WHERE stage IN ('ready', 'copy') ORDER BY id LIMIT 400`).all()).results || []).map(rowOf);
  const moved = (await d.prepare(`SELECT COUNT(*) AS n FROM tj_req WHERE stage IN ('queued', 'download', 'clean', 'check', 'rename') AND json_valid(data)
      AND (json_extract(data, '$.again') IS NOT NULL OR json_extract(data, '$.acct') != ?)`).bind(acctOf(c.cfg)).first() || {}).n || 0;
  const wait = relSort(rows.filter(r => relWaits(r) && !acctMoved(c, r)));
  /* 试的时候只数放行以后开的（以前就在传的不算）；放开以后数全部在传的 */
  const run = rows.filter(r => r.stage === 'copy' && (r.d.job || r.d.batch)), fresh = run.filter(r => relAt(r) >= rel.at);
  const m = c.memo.rel = { ...rel, wait, run: run.length, fresh: fresh.length, cap0: relCap(rel, c.cfg, fresh) };
  if (rel.phase === 'open' && !wait.some(r => r.d.wait === 'release') && !rows.some(r => acctMoved(c, r)) && !moved){
    await kvDel(c.env, 'pk:rel'); c.memo.rel = null;
    return clog(c, 0, '分批放行完了，照平常的规矩传');
  }
  const go1 = wait.slice(0, relRoom(c)).filter(r => r.stage === 'copy' && r.next > now() && r.d.wait === 'release').map(r => r.id);
  if (go1.length) await d.prepare('UPDATE tj_req SET next = ? WHERE id IN (SELECT value FROM json_each(?))').bind(now(), JSON.stringify(go1)).run();
}
/** 还能新开几部（不在放行 = 不限） */
function relRoom(c){
  const m = c.memo.rel;
  return m ? Math.max(0, (m.phase === 'open' ? budgetOf(c.cfg) - m.run : m.cap0 - m.fresh)) : Infinity;
}
/** 单个传输轮到了没有。回前面还有几部，-1 = 轮到了 */
function relAhead(c, r){
  if (!c.memo.rel) return -1;
  const i = c.memo.rel.wait.findIndex(x => x.id === r.id), n = i < 0 ? c.memo.rel.wait.length : i;
  return n < relRoom(c) ? -1 : n;
}
/** 开了一部 / 一批：从排队的里拿掉，占上名额 */
function relTook(c, ids){
  const m = c.memo.rel;
  if (!m) return;
  m.wait = m.wait.filter(x => !ids.includes(x.id)); m.run += ids.length; m.fresh += ids.length;
}
/** 放行以后开的那些读到东西了（没报流量用完）：往下一档走。from = 这个作业什么时候开的 */
async function relProof(c, bytes, done, from){
  const m = c.memo.rel;
  if (!m || m.phase === 'open' || !(from >= m.since) || !(done && bytes > 0 || bytes >= LIMIT.relProof)) return;
  m.phase = m.phase === 'probe' ? 'few' : 'open'; m.since = now(); m.cap0 = Math.min(1 + LIMIT.relFew, budgetOf(c.cfg));
  await kvPut(c.env, 'pk:rel', { at: m.at, why: m.why, phase: m.phase, since: m.since }).catch(() => {});
  await clog(c, 0, '分批放行：读到 ' + gb(bytes) + '，流量没再报用完，' + (m.phase === 'few' ? '再放 ' + LIMIT.relFew + ' 部' : '接下来在传的不超过 ' + budgetOf(c.cfg) + ' 部，空出来就补') + '（还有 ' + m.wait.length + ' 部在排）');
}
function relWait(c, r, ahead){
  r.d.wait = 'release'; r.note = relText(c.memo.rel.why, ahead); r.next = now() + 10 * MIN;
}
/** 不花流量地试一下：找一个还在 PikPak 上的视频，问它的详情（流量用完时就是这一下报错）。回 'ok' / 'over' / 'error' / ''（没有能问的） */
async function trafficAsk(c, rows){
  if (!c.cfg.pkUser || !c.cfg.pkPass) return '';
  for (const r of rows.filter(x => x.d.file).slice(0, 3)){
    try {
      let id = r.d.file;
      if (r.src === 'tv' || r.d.kind === 'dir'){
        const f = (await pkChildren(c, id)).find(x => x.kind !== 'drive#folder' && VIDEO_RE.test(x.name || ''));
        if (!f) continue;
        id = f.id;
      }
      const f = await pkCall(c, 'GET', '/drive/v1/files/' + encodeURIComponent(id), { q: { thumbnail_size: 'SIZE_SMALL' } });
      if (f.kind === 'drive#folder' || f.trashed) continue;
      return 'ok';
    } catch (e){
      if (e.budget) throw e;
      if (e.traffic) return 'over';
      if (e.notFound || e.status === 404) continue;
      return 'error';
    }
  }
  return '';
}
const monthOf = (t) => { const d = new Date(t); return d.getUTCFullYear() * 12 + d.getUTCMonth(); };
/** 跨月了没有：PikPak 按哪个时区算不知道，UTC 和北京时间的月初都算 */
const newMonth = (a, b) => monthOf(a) !== monthOf(b) || monthOf(a + 8 * HOUR) !== monthOf(b + 8 * HOUR);
/** 流量用完的时候定时探（每轮末尾）。最省流量的先来：
    1. 问一个视频的详情（0 流量）：还报用完 = 没恢复；
    2. rclone 报的、或者没有能问的：再用传输的 pikpak-probe 读 2 MB 确认（rclone 登的可能不是同一个账号）；
    3. 两样都没法用：看额度接口；还不行就放开让一部去试（又报用完的话间隔接着往上数）
    恢复了：清掉、叫醒等着的 */
async function trafficStep(c){
  const v = await pkTraffic(c), t = now();
  if (!v) return '';
  const seen = v.probeAt || v.at;
  if (t < (v.nextAt || 0) && !newMonth(seen, t) && !(v.resetAt > 0 && v.resetAt <= t && seen < v.resetAt)) return '';
  if (c.n > c.max - 8) return '';
  const rows = ((await (await db(c.env)).prepare("SELECT * FROM tj_req WHERE stage IN ('clean', 'ready', 'copy', 'verify') ORDER BY next ASC LIMIT 200").all()).results || []).map(rowOf);
  /* 3.4.5：旧账号上的在新账号上是 404，拿来探只会一直探不通：跳过；剩下的一条都没有 = 换过账号，直接当恢复，先放一部去试 */
  const all = rows.length;
  for (let i = rows.length - 1; i >= 0; i--) if (acctMoved(c, rows[i])) rows.splice(i, 1);
  let k = all && !rows.length ? 'ok' : await trafficAsk(c, rows);
  if (rows.length && (k === 'ok' && v.src === 'rclone' || !k || k === 'error')){
    const r = rows.find(x => x.d.item && x.d.kind);
    if (r && !depOpenUntil(c, 'vps') && (await tfCaps(c)).probe){
      try {
        const j = await tf(c, 'pikpak-probe', withSub(r, { item: r.d.item, kind: r.d.kind }), 60000);
        if (j.ok) k = 'ok';
        else if (PK_TRAFFIC.test(String(j.error || ''))){ await pkTrafficMark(c, j.error, 'rclone'); k = 'over'; }
        else if (j.verify) k = 'ok';                      // 拦在人机验证 = 不是流量的事了（人机验证另有一套）
        else k = k || 'error';
      } catch (e){ if (e.budget) throw e; if (e.switching) return ''; k = e.traffic ? 'over' : k || 'error'; }
    }
  }
  const q = await pkQuota(c, true);
  if (!k){
    if (q && q.src === 'pikpak' && q.limit) k = q.used < q.limit ? 'ok' : 'over';
    else if (!rows.length) k = 'error';                   // 流水线是空的：不急，下次再说
    else k = 'ok';
  }
  const n = (v.n || 0) + 1, cur = c.memo.pkt;
  if (k !== 'ok'){
    await trafficSave(c, { ...cur, n, probeAt: t, nextAt: t + extGap(n), resetAt: q ? q.resetAt || 0 : cur.resetAt || 0 });
    return k;
  }
  await trafficSave(c, { off: t, since: v.since, n });
  await trafficStamp(c);
  await flush(c);
  await relStart(c.env, 'traffic', true);
  await clog(c, 0, 'PikPak 下载流量恢复了（停了约 ' + durText(t - v.since) + '）：先放 1 部去试，没再报用完就分批接着传；因为它判失败的分批放回去');
  return 'ok';
}
/** PikPak 的流量额度：GET /vip/v1/quantity/list?type=transfer。官方没有文档，字段名按几种常见写法认，认不出来就把数字原样留在 raw 里，
    用这个月传完的字节顶上（src: 'own'，偏小：重读、别处下载的不算）。问不到不算出错 */
function quotaPick(o){
  if (!o || typeof o !== 'object') return null;
  const get = (ks) => { for (const k of ks) if (o[k] != null && o[k] !== '' && Number.isFinite(Number(o[k]))) return Number(o[k]); return null; };
  const limit = get(['total_assets', 'total', 'limit', 'quota', 'total_size', 'max']);
  let used = get(['used', 'used_assets', 'usage', 'used_size', 'assets']);
  const left = get(['remain', 'remaining', 'left', 'available', 'surplus']);
  if (used == null && left != null && limit) used = limit - left;
  return limit > 0 && used != null && used >= 0 ? { used, limit } : null;
}
function quotaTime(...os){
  for (const o of os) if (o && typeof o === 'object') for (const k of ['reset_time', 'expire_time', 'expires_time', 'expire_at', 'end_time']){
    const x = o[k]; if (!x) continue;
    const n = Number(x), t = n > 0 ? (n < 1e12 ? n * 1000 : n) : Date.parse(x);
    if (t > now() && t < now() + 400 * DAY) return t;
  }
  return 0;
}
async function pkQuota(c, force){
  if (!c.cfg.pkUser || !c.cfg.pkPass) return null;
  const old = (await kvGet(c.env, 'pk:quota').catch(() => null)) || {}, t = now();
  if (!force && t - (old.tryAt || 0) < LIMIT.quotaEvery) return old;
  if (c.n > c.max - 5 || depOpenUntil(c, 'pikpak')) return old;
  const v = { ...old, tryAt: t };
  let dl = null;
  try {
    const j = await pkCall(c, 'GET', '/vip/v1/quantity/list', { q: { type: 'transfer', limit: 200 }, soft: 1 });
    /* 线上 12-21：transfer.download = { info: '', total_assets: 0, assets: 0 }：挨个找有数的那一层（上限是 0 = 没给） */
    const boxes = [j.transfer, j.base, j.data, j].filter(x => x && typeof x === 'object' && x.download && typeof x.download === 'object');
    const box = boxes.find(x => quotaPick(x.download)) || boxes[0] || {};
    dl = quotaPick(box.download);
    const reset = dl ? quotaTime(box.download) : 0, end = quotaTime(box, j.base, j);      // 外层的到期时间多半是会员的，不当成重置
    v.offline = quotaPick(box.offline); v.upload = quotaPick(box.upload);
    v.resetAt = reset && reset < t + 35 * DAY ? reset : 0;
    v.expireAt = end;
    v.raw = JSON.stringify({ keys: Object.keys(j), ...Object.fromEntries(['transfer', 'base', 'data'].filter(k => j[k] && j[k].download).map(k => [k, j[k].download])) }).slice(0, 500);
    delete v.err;
  } catch (e){ if (e.budget) throw e; v.err = String((e && e.message) || e).slice(0, 160); }
  const mark = await pkTraffic(c);
  /* 接口说没用完、下载却报用完 = 字段认错了（或者不是同一个数）：信报错里的数 */
  if (dl && mark && mark.used && dl.used < mark.limit * 0.98) dl = null;
  if (dl){ v.src = 'pikpak'; v.used = dl.used; v.limit = dl.limit; v.at = t; }
  else if (mark && mark.used){ v.src = 'error'; v.used = mark.used; v.limit = mark.limit; v.at = mark.at; }
  else {
    const m0 = new Date(t), from = Date.UTC(m0.getUTCFullYear(), m0.getUTCMonth(), 1);
    const x = await (await db(c.env)).prepare(`SELECT SUM(CASE WHEN json_valid(data) THEN COALESCE(json_extract(data, '$.bytes'), 0) ELSE 0 END) AS b
        FROM tj_req INDEXED BY tj_req_stage WHERE stage = 'done' AND since >= ?`).bind(from).first();
    v.src = 'own'; v.used = Number(x && x.b) || 0; v.limit = v.limit || 0; v.at = t;
  }
  /* 每天用多少：最近 3 天的样本（换了来源、数字变小 = 重置了，从头记） */
  let ss = v.ssrc === v.src && Array.isArray(v.samples) ? v.samples : [];
  if (ss.length && ss[ss.length - 1][1] > v.used) ss = [];
  if (!ss.length || v.at - ss[ss.length - 1][0] >= HOUR - MIN) ss = ss.concat([[v.at, v.used]]);
  v.samples = ss.filter(x => x[0] >= t - 3 * DAY).slice(-80); v.ssrc = v.src;
  const a = v.samples[0], b = v.samples[v.samples.length - 1];
  v.perDay = a && b && b[0] - a[0] >= 6 * HOUR ? Math.round((b[1] - a[1]) / (b[0] - a[0]) * DAY) : 0;
  v.fullAt = v.limit && v.used < v.limit && v.perDay > 0 ? Math.round(v.at + (v.limit - v.used) / v.perDay * DAY) : 0;
  await kvPut(c.env, 'pk:quota', v).catch(() => {});
  return v;
}
/** PikPak 剩多少空间（/drive/v1/about，不花流量）。推送前看它（stQueued），别塞满 */
async function pkSpace(c, ask){
  if (c.memo.pks === undefined) c.memo.pks = await kvGet(c.env, 'pk:space').catch(() => null);
  let v = c.memo.pks;
  if (!ask || !c.cfg.pkUser || !c.cfg.pkPass) return v;
  const t = now(), tight = !!(await pkTraffic(c)) || (v && v.limit && v.limit - v.usage < v.limit / 4);
  if (v && t - (v.tryAt || 0) < (tight ? 10 * MIN : LIMIT.pkSpaceEvery)) return v;
  if (c.n > c.max - 5 || depOpenUntil(c, 'pikpak')) return v;
  try {
    const q = (await pkCall(c, 'GET', '/drive/v1/about', { soft: 1 })).quota || {};
    v = { at: t, tryAt: t, limit: Number(q.limit) || 0, usage: Number(q.usage) || 0 };
  } catch (e){ if (e.budget) throw e; v = { ...(v || {}), tryAt: t }; }
  c.memo.pks = v;
  await kvPut(c.env, 'pk:space', v).catch(() => {});
  return v;
}
/** 推这一个规格之前看 PikPak 装不装得下（正在云下载的按还没算进用量扣掉）。回装不下的原因；不知道剩多少、一个小时以前的不拦 */
async function pkRoom(c, mb){
  const v = await pkSpace(c);
  if (!(v && v.limit > 0) || now() - (v.at || 0) > HOUR) return '';
  const need = (Number(mb) || 0) * 1048576, keep = Math.min(LIMIT.pkReserve, v.limit * 0.03);
  const free = v.limit - v.usage - ((c.slots && c.slots.pkBytes) || 0);
  if (need + keep > v.limit) return '';                    // 比整个网盘还大：照旧推，让它自己报
  return free - keep >= need ? '' : 'PikPak 空间不够了（剩 ' + gb(free) + '，这一部要 ' + gb(need) + '），传走一些腾出来自己接着推';
}
/* ── 3.5 失败以后自己重来：原因码 → [隔多久, 怎么来] 一步一步试，用完就真放弃 ──
   again = 从出事的那一步接着来；clean = 把 Dropbox 上没传对的那份删掉（传输只删带追踪码的）重传；next = 换下一个规格；look = 看索引里有没有新规格
   读掉的字节（burn）接着算，不清零：重来不会绕过下载量封顶 */
const REV = {
  pk_traffic:   [[10 * MIN, 'again'], [6 * HOUR, 'again'], [DAY, 'again'], [3 * DAY, 'again'], [7 * DAY, 'again']],
  dropbox_full: [[10 * MIN, 'again'], [6 * HOUR, 'again'], [DAY, 'again'], [3 * DAY, 'again'], [7 * DAY, 'again']],
  dep:          [[10 * MIN, 'again'], [HOUR, 'again'], [6 * HOUR, 'again'], [DAY, 'again'], [3 * DAY, 'again'], [7 * DAY, 'again']],
  vps:          [[HOUR, 'again'], [6 * HOUR, 'again'], [DAY, 'again'], [3 * DAY, 'again'], [7 * DAY, 'next']],
  stall:        [[HOUR, 'again'], [6 * HOUR, 'again'], [DAY, 'next'], [3 * DAY, 'next']],
  auth:         [[6 * HOUR, 'again'], [DAY, 'again'], [3 * DAY, 'again'], [7 * DAY, 'again']],
  pk_full:      [[6 * HOUR, 'again'], [DAY, 'again'], [3 * DAY, 'again'], [7 * DAY, 'again']],
  pk_mismatch:  [[6 * HOUR, 'again'], [DAY, 'again'], [3 * DAY, 'again'], [7 * DAY, 'again']],
  dir_missing:  [[HOUR, 'again'], [DAY, 'next'], [3 * DAY, 'next']],
  verify:       [[HOUR, 'clean'], [DAY, 'next'], [3 * DAY, 'next']],
  rename:       [[HOUR, 'again'], [DAY, 'next']],
  internal:     [[HOUR, 'again'], [DAY, 'next']],
  other:        [[HOUR, 'again'], [DAY, 'again'], [3 * DAY, 'next']],
  nores:        [[DAY, 'look'], [3 * DAY, 'look'], [7 * DAY, 'look'], [14 * DAY, 'look'], [14 * DAY, 'look']],
};
/** 用完了还不行、或者只有人能改的：一句话「要人做什么」 */
const NEED = {
  nores: '不用：索引里没有能下完的规格，有新帖子再请求', pk_traffic: 'PikPak 换个有流量的账号', dropbox_full: '给 Dropbox 腾空间', dep: '看哪个依赖一直连不上',
  vps: '看 VPS 上的 rclone', stall: '看 VPS 的网速', auth: '重新授权 / 填口令（看原因里写的是哪一个）', pk_full: '给 PikPak 腾空间', pk_mismatch: '把 VPS 的 pikpak: 远端换成和请求添加一样的账号',
  dir_missing: '看 VPS 的 rclone 能不能列出 PikPak 的 /auto', verify: '看 Dropbox 上那份为什么总对不上', rename: '看 PikPak 上那个文件夹', internal: '程序的问题，把日志发给开发', other: '看原因',
};
const revCode = (r) => /依赖一天都连不上/.test(r.note || '') ? 'dep' : codeOf(r);
/** 这一条失败的什么时候自己再来：{ at（0 = 不会了）, how, n, max } */
function nextRev(r){
  const code = revCode(r), steps = REV[code] || REV.other, n = (r.d.revc && r.d.revc[code]) || 0;
  const st = r.d.revEnd || (r.d.rev || 0) >= LIMIT.revTotal ? null : steps[n];
  return { code, n, max: steps.length, at: st ? (r.d.revAt || r.since || 0) + st[0] : 0, how: st ? st[1] : '' };
}
async function revive(c){
  const d = await db(c.env), t = now();
  if (await trafficHold(c) || c.memo.rel && c.memo.rel.phase !== 'open') return 0;      // 3.4.3：还在试着放行，先不添
  if (!(await lease(c.env, 'revive', LIMIT.revEvery - 5000))) return 0;
  const rows = ((await d.prepare("SELECT * FROM tj_req INDEXED BY tj_req_stage WHERE stage = 'failed' AND since >= ? ORDER BY since LIMIT 500")
    .bind(t - LIMIT.revDays * DAY).all()).results || []).map(rowOf).filter(r => { r.nr = nextRev(r); return r.nr.at && r.nr.at <= t; });
  if (!rows.length) return 0;
  const dsts = (await tfCaps(c)).dsts, full = Object.entries(await fullMap(c)).some(([k, f]) => f.until > t && (!dsts.length || dsts.includes(k))),      // 到点了没人去试的不挡：放回去的就是去试的那一部
         down = Object.keys(DEPS).some(k => depOpenUntil(c, k));
  /* 只动 data：updated 是给 App / 「一天内刚失败过」用的，看一眼索引不算动过 */
  const mark = (r) => d.prepare('UPDATE tj_req SET data = ?, rev = rev + 1 WHERE id = ? AND rev = ?').bind(JSON.stringify(r.d), r.id, r.rev).run();
  let n = 0, seen = 0;
  for (const r of rows){
    if (n >= LIMIT.revPer || ++seen > 20 || c.n > c.max - 4) break;
    const { code, how } = r.nr;
    if (code === 'dropbox_full' && full || (code === 'dep' || code === 'vps') && down) continue;
    /* 同一部后来又有别的请求了（在进行、传完了、被取消了、又失败了）：旧的这条不再动，不会拉两份 */
    if (await d.prepare('SELECT id FROM tj_req WHERE src = ? AND tmdb = ? AND season = ? AND id > ? LIMIT 1').bind(r.src, r.tmdb, r.season, r.id).first() || await liveOther(c.env, r)){
      r.d.revEnd = 1; await mark(r); continue;
    }
    const why = r.note, count = () => { r.d.revc = { ...(r.d.revc || {}), [code]: r.nr.n + 1 }; };
    if (how === 'look'){
      if (depOpenUntil(c, 'lb')) continue;
      n++;
      let v;
      try { v = await lbVersions(c, r.src, r.tmdb, r.src === 'tv' ? r.season : 0); }
      catch (e){ if (e.budget) throw e; if (e.status !== 404) continue; v = { items: [] }; }
      const tried = new Set(r.d.tried || []), bad = await badTids(c);
      const fresh = wantOf(v.items, r.d.want).filter(x => !tried.has(x.tid) && !bad[badKey(r.src, x.tid)]);
      count(); r.d.revAt = t;
      if (!fresh.length){ await mark(r); continue; }
      const keep = r.d.tried || [];
      rewind(r, c.cfg);
      r.d.tried = keep;                                      // 试过的不再试
      r.note = '索引里有新的规格了，接着来';
    } else {
      const { burn, burnN } = r.d, landed = r.d.item && r.d.kind;
      if (landed && (how === 'clean' || how === 'next') && ['copy', 'verify'].includes(r.d.lastStage)){
        try { await tf(c, 'drop', withDst(r, withSub(r, { item: r.d.item, kind: r.d.kind }))); }
        catch (e){ if (e.budget) throw e; if (!(e.status === 400 && !needFix(e))) continue; }      // 400 = 名字里没有追踪码，不删；别的下次再来
      }
      count();
      rewind(r, c.cfg);
      if (how === 'next'){ r.d.lastStage = r.stage; await dropPk(c, r); r.stage = 'queued'; r.note = '换下一个规格再来'; }
      else {
        if (burn){ r.d.burn = burn; if (burnN) r.d.burnN = burnN; }
        if (how === 'clean'){ r.stage = 'copy'; r.d.vtries = 0; r.d.fromPk = r.d.fromPk ? 0 : 1; if (!r.d.fromPk) r.d.webTried = 1; delete r.d.redo; delete r.d.left; }
        r.note = '自己接着来';
      }
      n++;
    }
    delete r.d.revAt;
    r.d.rev = (r.d.rev || 0) + 1;
    if (!(await saveReq(c.env, r))) continue;
    await clog(c, r.id, '自己重来（' + code + ' 第 ' + (r.nr.n + 1) + ' / ' + r.nr.max + ' 次，从「' + STAGE_TEXT[r.stage] + '」）：原来失败是因为 ' + String(why).slice(0, 120));
  }
  return n;
}
/** 换规格：PikPak 上的任务和文件清掉（尽量），这个规格算试过 */
async function dropPk(c, r){
  if (c.cfg.pkUser) for (const f of [() => r.d.task && pkDelTasks(c, [r.d.task], true), () => r.d.file && pkTrash(c, [r.d.file]), () => r.d.junk && pkTrash(c, [r.d.junk])])
    try { await f(); } catch (e){ if (e.budget) throw e; }
  if (r.d.cur && r.d.cur.tid != null) r.d.tried = [...new Set([...(r.d.tried || []), r.d.cur.tid])];
  forget(r);
  for (const k of ['cstart', 'redo', 'left', 'spaceWait', 'gone']) delete r.d[k];
}
/* ── 3.4 报过「满了」的 Dropbox（sp:full = { [目标]: { at, since, n, until, free } }）：没报空间的、报得不准的（团队空间、rclone 溢出）只看剩余会一直以为有，
   线上就这样把三部剧整份重读了 178 次。报满以后歇着，到 until 放一部去试（试的那一下就把 until 往后推，别的接着等）；
   剩余比报满的时候多出 10 GB 以上 = 真的腾出来了，或者传成功了：清掉 ── */
async function fullMap(c){
  if (c.memo.full === undefined) c.memo.full = (await kvGet(c.env, 'sp:full').catch(() => null)) || {};
  return c.memo.full;
}
const fullSave = (c) => kvPut(c.env, 'sp:full', c.memo.full).catch(() => {});
const primaryOf = async (c) => (await tfCaps(c)).dsts[0] || 'dropbox:';
/** 一个目标剩多少：配额是硬上限（用量到了配额 = 0，不信 rclone 溢出的剩余）；null = 没问成，Infinity = 问到了但没报配额 */
function freeOf(x){
  if (!x || !x.ok) return null;
  const total = Number(x.total) || 0, used = Number(x.used) || 0;
  if (!(total > 0)) return Infinity;
  const real = Math.max(0, total - used);
  return x.free == null ? real : Math.min(real, Math.max(0, Number(x.free) || 0));
}
async function fullMark(c, rm){
  const m = await fullMap(c), old = m[rm], t = now();
  const n = old ? old.n || 0 : 0, f = freeOf(((await spaceOf(c)) || []).find(x => x.remote === rm));
  /* 还在歇着（同一批好几部一起报、去试的那一部已经往后推过了）：不再推一次 */
  const held = old && old.until > t;
  m[rm] = { at: t, since: (old && old.since) || t, n: held ? n : n + 1, until: held ? old.until : t + extGap(n), free: f != null && Number.isFinite(f) ? f : null };
  await fullSave(c);
  c.memo.sm = undefined;
  const sp = await kvGet(c.env, 'tf:space').catch(() => null);         // 下一轮重新问剩多少
  if (sp) await kvPut(c.env, 'tf:space', { ...sp, at: 0 }).catch(() => {});
}
/** 开了一个传到 rm 的作业：rm 报过满的话这就是去试的那一个，别的等到下一次 */
async function fullTry(c, rm){
  const m = await fullMap(c), f = m[rm];
  if (!f) return;
  f.until = now() + extGap(f.n || 0); f.n = (f.n || 0) + 1;
  await fullSave(c);
  c.memo.sm = undefined;
}
async function fullClear(c, rm, why){
  const m = await fullMap(c);
  if (!m[rm]) return;
  delete m[rm];
  await fullSave(c);
  c.memo.sm = undefined;
  /* 3.5：因为它满才「重下太多次」歇着的：叫醒，再给一次整份的量 */
  await (await db(c.env)).prepare(`UPDATE tj_req SET next = ?, data = json_remove(data, '$.restUntil') WHERE stage = 'copy' AND json_valid(data)
      AND json_extract(data, '$.wait') = 'burn' AND json_extract(data, '$.spaceWait') = ?`).bind(now(), rm).run();
  await clog(c, 0, rm + ' 有空间了（' + why + '），等空间的接着传');
}
async function spaceOf(c){
  if (c.memo.space !== undefined) return c.memo.space;
  let v = await kvGet(c.env, 'tf:space').catch(() => null);
  if ((!v || now() - (v.at || 0) > LIMIT.spaceEvery) && !depOpenUntil(c, 'vps') && c.n < c.max - 4){
    try {
      const j = await tf(c, 'about', {});
      if (Array.isArray(j.dropboxes)){
        v = { at: now(), list: j.dropboxes.slice(0, 20).map(x => ({ remote: String(x.remote || ''), ok: x.ok === false ? 0 : 1,
              total: Number(x.total) || 0, used: Number(x.used) || 0, free: x.free == null ? null : Number(x.free) || 0 })) };
        await kvPut(c.env, 'tf:space', v).catch(() => {});
      }
    } catch (e){ if (e.budget) throw e; }
  }
  return (c.memo.space = v && Array.isArray(v.list) && v.list.length ? v.list : null);
}
/** 配了多个目标（传输认 dst）：这一轮的空间账本；只有一个目标 / 传输不认 → null。还不知道各剩多少 → { unknown: 1 } */
async function spaceModel(c){
  if (c.memo.sm !== undefined) return c.memo.sm;
  c.memo.sm = null;
  const caps = await tfCaps(c);
  if (!caps.dst || !caps.dsts.length) return null;
  const sp = await spaceOf(c), single = caps.dsts.length < 2;
  /* 3.4：只有一个目标也看（以前完全不看，满了就一直整份重读）；没问成 / 没报配额的不拦，只看报没报过满 */
  if (!sp && !single) return (c.memo.sm = { unknown: 1, dsts: caps.dsts, primary: caps.dsts[0] });
  const sm = await buildModel(c.env, caps.dsts, sp || []);
  sm.single = single;
  if (single && sm.free[sm.primary] == null) sm.free[sm.primary] = Infinity;
  const m = await fullMap(c);
  /* 3.5：换了 Dropbox、改了远端名字：不在设置里的不管了 */
  for (const k of Object.keys(m)) if (!caps.dsts.includes(k)){ delete m[k]; await fullSave(c); }
  sm.held = {};
  for (const rm of caps.dsts){
    const f = m[rm];
    if (!f) continue;
    if (f.free != null && Number.isFinite(sm.free[rm]) && sm.free[rm] - f.free >= LIMIT.spaceGrew){ await fullClear(c, rm, '剩余多出 ' + gb(sm.free[rm] - f.free)); continue; }
    if (f.until > now()){ sm.held[rm] = f; sm.free[rm] = 0; }
  }
  return (c.memo.sm = sm);
}
/** 只有一个目标：这一条现在装不装得下（3.4）。回 '' = 能传；不然是写给人看的原因。need = 还要传多少（0 = 不知道） */
function soloFull(sm, need, self){
  const rm = sm.primary, f = sm.held[rm];
  if (f) return rm + ' 满了（上一次传到一半报空间不够）：' + bjt(f.until) + ' 再放一部去试，腾出空间会马上接着传';
  const room = sm.free[rm] - (sm.pinnedOn[rm] || 0) + (self || 0) - LIMIT.spaceMargin;
  if (!Number.isFinite(room) || room >= need * 1.1) return '';
  return rm + ' 装不下（剩 ' + gb(sm.free[rm]) + (sm.pinnedOn[rm] ? '，在传的还要 ' + gb(sm.pinnedOn[rm] - (self || 0)) : '') + '，这一部要 ' + gb(need) + '，还差 ' +
         gb(need * 1.1 - room) + '，含预留 20 GB）：有空间自己接着传';
}
/** 空间账本：各目标剩多少（free）、还没落地的定了目标的占多少（pinnedOn）、没定目标的按组的目标占多少（looseOn）、每一组在哪（groups） */
async function buildModel(env, dsts, sp){
  const primary = dsts[0];
  /* 流水线上的（走 stage 索引）+ 已经发行、落在备用里还没合并的（tj_spare）；点过合并完成的不算落在备用里 */
  const rows = ((await (await db(env)).prepare(`SELECT id, src, tmdb, stage,
      CASE WHEN json_valid(data) THEN json_extract(data, '$.dst') END AS dst,
      CASE WHEN json_valid(data) THEN COALESCE(json_extract(data, '$.dstAt'), json_extract(data, '$.cstart'), 0) END AS at,
      CASE WHEN json_valid(data) THEN json_extract(data, '$.cstart') END AS cs,
      CASE WHEN json_valid(data) THEN COALESCE(json_extract(data, '$.bytes'), json_extract(data, '$.cur.mb') * 1048576, 0) ELSE 0 END AS b
      FROM tj_req WHERE stage IN ('queued', 'download', 'clean', 'check', 'rename', 'ready', 'copy', 'verify', 'purge', 'release')
        AND id NOT IN (SELECT rid FROM tj_spare WHERE merged > 0)
      UNION ALL
      SELECT r.id, r.src, r.tmdb, r.stage, s.dst, 0, NULL, 0 FROM tj_spare s JOIN tj_req r ON r.id = s.rid
      WHERE s.merged = 0 AND r.stage = 'done'`).all()).results || []);
  const free = {};
  for (const rm of dsts){ const x = sp.find(y => y.remote === rm); free[rm] = freeOf(x); }
  const groups = new Map(), pinnedOn = {}, looseOn = {};
  /* 这一条在哪：自己的 dst（不在设置里的不算）；3.2 以前开过传输、没有 dst 的 = 主目标 */
  const own = (x) => x.dst ? (dsts.includes(x.dst) ? x.dst : '') : (x.cs ? primary : '');
  for (const x of rows){
    const k = groupKey(x);
    let g = groups.get(k);
    if (!g) groups.set(k, g = { pin: '', at: -1, landed: '', pinned: 0, loose: 0, n: 0 });
    const d = own(x), b = Number(x.b) || 0;
    if (LANDED.has(x.stage)){ if (d && d !== primary && !g.landed) g.landed = d; continue; }
    g.n++;
    if (d){ g.pinned += b; pinnedOn[d] = (pinnedOn[d] || 0) + b; if (Number(x.at) >= g.at){ g.at = Number(x.at); g.pin = d; } }
    else g.loose += b;
  }
  for (const g of groups.values()){ const t = g.landed || g.pin; if (t && g.loose) looseOn[t] = (looseOn[t] || 0) + g.loose; }
  return { primary, dsts, free, groups, pinnedOn, looseOn };
}
const targetOf = (g) => g ? (g.landed || g.pin) : '';
/** key 这一组在 rm 上还能放多少（这一组自己没定目标的那些已经算在它的目标里，量自己的时候加回来；另外留 spaceMargin） */
function roomOn(sm, rm, key){
  if (sm.free[rm] == null) return -Infinity;
  const g = sm.groups.get(key);
  const self = g && targetOf(g) === rm ? g.loose : 0;
  return sm.free[rm] - (sm.pinnedOn[rm] || 0) - (sm.looseOn[rm] || 0) + self - LIMIT.spaceMargin;
}
const spaceText = (sm, key) => sm.dsts.map(rm => rm + ' 剩 ' + (sm.free[rm] == null || sm.free[rm] === Infinity ? '?' : gb(Math.max(0, roomOn(sm, rm, key) + LIMIT.spaceMargin)))).join('，');
/** 这一组该放哪：{ dst } / { dst, from }（整组从 from 换过来）/ { wait: 说明 } */
function placeGroup(sm, key){
  const g = sm.groups.get(key) || { pin: '', landed: '', pinned: 0, loose: 0 };
  const fits = (rm, b) => roomOn(sm, rm, key) >= b * 1.1;
  if (g.landed){
    if (fits(g.landed, g.loose)) return { dst: g.landed };
    return { wait: '同一部剧的其他季在 ' + g.landed + '（备用空间，还没合并），它装不下这些了：合并完或者腾出空间再传（不分开放）' };
  }
  if (g.pin){
    if (fits(g.pin, g.loose)) return { dst: g.pin };
    for (const rm of sm.dsts) if (rm !== g.pin && fits(rm, g.loose + g.pinned)) return { dst: rm, from: g.pin };
    return { wait: 'Dropbox 都装不下这一部剧（' + spaceText(sm, key) + '），空出来再传' };
  }
  for (const rm of sm.dsts) if (fits(rm, g.loose)) return { dst: rm };
  return { wait: 'Dropbox 都满了（' + spaceText(sm, key) + '），空出来再传' };
}
/** 挑好了：这一轮里接着记账（这一组整组按 p.dst 算；整组换的把在传的那些也挪过去） */
function commitPlace(sm, key, p){
  let g = sm.groups.get(key);
  if (!g) sm.groups.set(key, g = { pin: '', at: -1, landed: '', pinned: 0, loose: 0, n: 0 });
  const t0 = targetOf(g);
  if (t0 && g.loose) sm.looseOn[t0] = Math.max(0, (sm.looseOn[t0] || 0) - g.loose);
  if (p.from){ sm.pinnedOn[p.from] = Math.max(0, (sm.pinnedOn[p.from] || 0) - g.pinned); sm.pinnedOn[p.dst] = (sm.pinnedOn[p.dst] || 0) + g.pinned; }
  if (!g.landed){ g.pin = p.dst; g.at = now(); }
  if (g.loose) sm.looseOn[targetOf(g)] = (sm.looseOn[targetOf(g)] || 0) + g.loose;
}
/** 换目标（整组换 / 传到一半满了）：在跑的单个作业停掉；之前在旧的那个上传过（一半）的记进 drops，新的那份核对一致以后删 */
async function switchTo(c, r, to, why){
  const from = r.d.dst || '';
  if (r.d.job){ await stopJob(c, r.d.job); burned(r); r.d.job = 0; }
  const partial = !!(r.d.cstart || r.d.rode || r.d.vtries || r.d.full || r.stage === 'verify');
  const drops = (r.d.drops || []).filter(x => x !== to);
  if (partial && from && from !== to && !drops.includes(from)) drops.push(from);
  if (drops.length) r.d.drops = drops; else delete r.d.drops;
  r.d.dst = to; r.d.dstAt = now(); r.d.cb = 0; r.d.cbAt = now(); r.d.ctries = 0; r.d.vtries = 0;
  delete r.d.cretry; delete r.d.full; delete r.d.vbad; delete r.d.spaceWait; delete r.d.left;
  await clog(c, r.id, why + '：整个文件夹传到 ' + to + (r.d.drops ? '（' + r.d.drops.join('、') + ' 上传过的那份，新的核对一致以后删掉）' : ''));
  if (r.stage === 'verify') go(r, 'copy', '整组换到 ' + to + '，整个文件夹重新传');
  else r.next = now();
}
/** 同一组整组换了目标（别的季在别处换过去了）：还没落地、不在批量作业里的这一条跟过去 */
async function followGroup(c, r){
  if (!r.d.dst || r.d.batch) return;
  const sm = await spaceModel(c);
  if (!sm || sm.unknown) return;
  const to = targetOf(sm.groups.get(groupKey(r)));
  if (!to || to === r.d.dst) return;
  await switchTo(c, r, to, '同一部剧整组换到了 ' + to);
}
/** 传到一半 at 满了（insufficient_space）：整组换到下一个装得下的；同组有季落在 at（备用、没合并）→ 不分开放，等它腾出空间。
    回 true = 处理了（换了 / 等着）；false = 只有一个目标（照旧出错重试） */
async function spaceFull(c, r, at){
  const sm = await spaceModel(c);
  /* 3.4：只有一个目标 / 传输不认 dst：等着，不算出错（以前三次就判失败，再被整份重传） */
  if (!sm || sm.unknown || sm.single){
    r.d.spaceWait = at; r.d.wait = 'space';
    r.note = (sm && sm.single && soloFull(sm, Number(r.d.left) || estBytes(r), r.d.cstart ? estBytes(r) : 0)) || at + ' 满了，空出来接着传';
    const f = (await fullMap(c))[at];
    r.next = clamp((f && f.until) || 0, now() + 5 * MIN, now() + 30 * MIN);
    c.memo.dstFull = c.memo.dstFull || r.note;
    return true;
  }
  sm.free[at] = 0;                                           // 这一轮当它满了
  const key = groupKey(r), g = sm.groups.get(key);
  const wait = (why) => { r.d.spaceWait = at; r.d.wait = 'space'; r.note = why; r.next = now() + 10 * MIN; c.memo.dstFull = c.memo.dstFull || why; };
  if (g && g.landed === at){ wait(at + ' 满了：同一部剧的其他季在它上面（还没合并），等它腾出空间接着传（不分开放）'); return true; }
  const need = g ? g.pinned + g.loose : estBytes(r);
  /* 同一部剧有季落在别的备用里（还没合并）：只能换到那一个（不分到第三个去）；不然按顺序（主的优先） */
  const cand = g && g.landed ? [g.landed] : sm.dsts;
  for (const rm of cand){
    if (rm === at || roomOn(sm, rm, key) < need * 1.1) continue;
    commitPlace(sm, key, { dst: rm, from: at });
    await switchTo(c, r, rm, at + ' 满了，整部剧换到 ' + rm);
    return true;
  }
  wait(at + ' 满了，别的 Dropbox 也装不下这一部剧（' + spaceText(sm, key) + '），空出来接着传');
  return true;
}
/** 等过空间的（spaceWait）开传之前再看一眼：那边腾出来了就接着传；还不够就看能不能整组换；都不行接着等。回 true = 现在传 */
async function spaceRetry(c, r){
  const sm = await spaceModel(c);
  if (!sm || sm.single){
    const rm = sm ? sm.primary : await primaryOf(c), f = (await fullMap(c))[rm], est = estBytes(r);
    if (sm ? !soloFull(sm, Number(r.d.left) > 0 ? Number(r.d.left) : est, r.d.cstart ? est : 0) : !(f && f.until > now())){ delete r.d.spaceWait; return true; }
    await spaceFull(c, r, rm);
    return false;
  }
  if (sm.unknown){ r.note = '还不知道各 Dropbox 剩多少，问到了接着传'; r.next = now() + 5 * MIN; return false; }
  const at = r.d.dst || sm.primary, key = groupKey(r);
  const need = Number(r.d.left) > 0 ? Number(r.d.left) : estBytes(r);
  const self = r.d.dst === at ? estBytes(r) : 0;             // 它自己（定了目标、没落地）已经算在 at 的占用里
  if (roomOn(sm, at, key) + self >= need * 1.1){ delete r.d.spaceWait; await clog(c, r.id, at + ' 腾出空间了，接着传'); return true; }
  const before = r.d.dst;
  await spaceFull(c, r, at);
  return r.d.dst !== before;
}
/** 3.3 用了备用空间的、还没点「合并完成」的：落地了的（tj_spare）= 要你合并的；还在往里传的（流水线上目标是备用的）单独数。
    all = 不截断（合并完成时用） */
async function spareOf(env, primary, all){
  const d = await db(env);
  const [going, landed] = await Promise.all([
    d.prepare(`SELECT id, src, season, title, stage, since,
        CASE WHEN json_valid(data) THEN json_extract(data, '$.dst') END AS dst,
        CASE WHEN json_valid(data) THEN json_extract(data, '$.item') END AS item,
        CASE WHEN json_valid(data) THEN json_extract(data, '$.sub') END AS sub,
        CASE WHEN json_valid(data) THEN COALESCE(json_extract(data, '$.bytes'), json_extract(data, '$.cur.mb') * 1048576, 0) ELSE 0 END AS b
        FROM tj_req WHERE stage IN ('queued', 'download', 'clean', 'check', 'rename', 'ready', 'copy', 'verify')`).all(),
    d.prepare(`SELECT r.id, r.src, r.season, r.title, r.stage, s.at AS since, s.dst AS dst,
        CASE WHEN json_valid(r.data) THEN json_extract(r.data, '$.item') END AS item,
        CASE WHEN json_valid(r.data) THEN json_extract(r.data, '$.sub') END AS sub,
        CASE WHEN json_valid(r.data) THEN COALESCE(json_extract(r.data, '$.bytes'), json_extract(r.data, '$.cur.mb') * 1048576, 0) ELSE 0 END AS b
        FROM tj_spare s JOIN tj_req r ON r.id = s.rid WHERE s.merged = 0 ORDER BY s.at, r.id LIMIT 1000`).all()
  ]);
  const by = new Map();
  const add = (x, isLanded) => {
    if (!x.dst || x.dst === primary) return;
    let s = by.get(x.dst);
    if (!s) by.set(x.dst, s = { remote: x.dst, landed: 0, landedBytes: 0, going: 0, goingBytes: 0, since: 0, items: [] });
    const b = Number(x.b) || 0;
    if (isLanded){ s.landed++; s.landedBytes += b; if (!s.since || x.since < s.since) s.since = x.since; }
    else { s.going++; s.goingBytes += b; }
    if (all || s.items.length < 40) s.items.push({ id: x.id, title: x.title || '', season: x.season || 0, src: x.src, stage: x.stage, item: x.item || '', sub: x.sub || '', bytes: b, landed: isLanded ? 1 : 0 });
  };
  for (const x of landed.results || []) add(x, true);
  for (const x of going.results || []) add(x, false);
  return [...by.values()];
}
/** 3.2.1：r.d.dst 那个 Dropbox 已经从传输设置里拿掉了（传输对它回 400「dst 不对」，这一条会一直卡着）→ 改回主目标：
    传 / 补传进主目标，核对对不上照旧补传，发行检查看主目标。只在传输明确说了它有哪些目标（caps 有 dst）时才这么判断 */
async function dstLive(c, r){
  if (!r.d.dst) return;
  const caps = await tfCaps(c);
  if (!caps.dst || !caps.dsts.length || caps.dsts.includes(r.d.dst)) return;
  await clog(c, r.id, '目标 ' + r.d.dst + ' 已经不在传输设置里了，改回主目标');
  delete r.d.dst;
}
/** 单个传输占几路：文件 1，文件夹（不知道的也算）4 */
const costOf = (r) => r.d.kind === 'file' ? 1 : LIMIT.dirCost;
/** 预算：B、用了几路、空几路、哪几批占着（except = 不算这一批，它要重开） */
function budget(c, except){
  const t = now(), B = budgetOf(c.cfg), run = c.memo.copying;
  const runs = (c.memo.runs || []).filter(b => b !== except && (!run || run.has(b.id)) && holdsVps(b));
  let used = (c.slots && c.slots.vpsCost) || 0;
  for (const b of runs) used += inflight(c, b, t);
  return { B, used, free: Math.max(0, B - used), runs };
}
/** 作业进度：这一轮批量问过（/api/link/jobs）就用那一份，没有再单独问 */
async function jobStatus(c, id){
  const m = c.memo.jobs && c.memo.jobs[id];
  if (m && !m.error) return m;
  try { return await tf(c, 'job', { jobid: id }); }
  catch (e){ if (transientErr(e) || e.budget || e.circuit || needFix(e)) throw e; return { finished: true, success: false, error: e.message }; }
}
/** 3.4.1：这一部从 PikPak 实际读了多少（每个作业完了、停了都记，不管成没成） */
function burned(r, bytes){ r.d.burn = (r.d.burn || 0) + Math.max(Number(bytes) || 0, r.d.cb || 0); r.d.cb = 0; }
async function stopJob(c, id){ await tf(c, 'stop', { jobid: id }).catch(e => { if (e.budget) throw e; }); }

/** 追踪码里的 TMDB 那一截：电影 m550，剧集 tv1399s2 */
const tmdbKey = (r) => r.src === 'tv' ? 'tv' + r.tmdb + 's' + (r.season || 1) : 'm' + r.tmdb;
/** 新请求先核对片库（v2.5）：片库里已经有带这个 TMDB 编号追踪码的那一部 → 不用再下，直接就绪。问不成就照常下 */
async function libHasAlready(c, r){
  if (r.d.dup !== undefined) return false;
  r.d.dup = 0;
  if (c.cfg.tagNames === false || depOpenUntil(c, 'stream')) return false;
  const key = tmdbKey(r);
  let s;
  /* 这一轮好几条新请求（请求中心一次提交的）：prefetch 已经一次问完了 */
  const m = c.memo.found;
  if (m && m.keys.has(key)) s = m.s;
  else {
    try { s = await streamSync(c, [], false, [], [key]); }
    catch (e){ if (e.budget) throw e; return false; }
  }
  const w = s && s.found && s.found[key];
  if (!w || (r.src === 'tv' && !w.ready)) return false;
  r.d.dup = 1;
  r.d.item = String(w.path || '').split('/').pop().split('#')[0];
  r.d.kind = w.kind === 'tv' ? 'dir' : 'file';
  r.d.tag = '';                                         // 那份是别的请求的追踪码，这一条不追踪
  r.d.ready = now(); r.d.lib = now();
  if (!w.auto) r.d.home = { path: w.path, at: now() };
  await clog(c, r.id, '片库里已经有了（追踪码 r' + w.code + '，在 ' + w.path + '），不用再下 → 可以播放');
  finish(r, '片库里已有，可以播放');
  return true;
}

/** 3.4.2：标题写着总集数、又不到 want 的不要（没写的留着，核对整季时按 want 数） */
const wantOf = (items, want) => (items || []).filter(x => !(want > 0 && Number(x.total) > 0 && Number(x.total) < want));
async function stQueued(c, r){
  const t = now();
  /* 2.9 复查：wait: 'hold' = 上一次推进时推送卡在影片库 / PikPak / 论坛账号的问题上（pushHold）。这一次重新看，还卡着再记上 */
  if (r.d.wait === 'hold') delete r.d.wait;
  if (await libHasAlready(c, r)) return;
  /* 2.8：这一轮前面那条碰上影片库 409（同一个源的闸门忙）：照它的 Retry-After 一起等，不算出错 */
  const busy = c.memo.lbBusy && c.memo.lbBusy[r.src];
  if (busy > t){ r.note = '影片库忙，' + Math.round((busy - t) / 1000) + ' 秒后再来'; r.next = busy; return; }
  if (!r.d.vers || !r.d.versAt || t - r.d.versAt > 6 * HOUR){
    let v;
    try { v = await lbVersions(c, r.src, r.tmdb, r.src === 'tv' ? r.season : 0); }
    catch (e){ if (e.status === 404) return fail(r, '影片库的索引里没有这部片了', 'nores'); throw e; }
    r.d.vers = wantOf(v.items, r.d.want).map(x => ({ tid: x.tid, t: String(x.title || '').slice(0, 200), mb: x.mb || 0, size: x.size || '',
      res: x.res || '', labels: (x.labels || []).slice(0, 6), total: x.total || 0 }));
    r.d.versAt = t;
    if (v.title) r.title = v.title;
    if (v.year) r.year = String(v.year);
    if (v.poster) r.poster = v.poster;
  }
  /* 3.0：别的请求推过、影片库说「该帖没有种子附件，也没有磁力链接」的帖子（tj_kv 的 bad:tid，记 7 天）：直接跳过，算试过，
     不再每条请求都去推一次（影片库每推一次都要去论坛读一遍帖子）。上一次结果不明的那个（pushTry）不跳 */
  const bad = await badTids(c);
  const skipped = [];
  for (const x of r.d.vers){
    if (bad[badKey(r.src, x.tid)] && !(r.d.tried || []).includes(x.tid) && !(r.d.pushTry && r.d.pushTry.tid === x.tid)){
      r.d.tried = [...(r.d.tried || []), x.tid]; skipped.push(x.t);
    }
  }
  if (skipped.length) await clog(c, r.id, '跳过 ' + skipped.length + ' 个没有种子的帖子（别的请求推过，影片库说没有种子附件也没有磁力链接）：' + skipped.slice(0, 3).join('；').slice(0, 300));
  const tried = new Set(r.d.tried || []);
  /* 2.8：上一次推送结果不明的那个规格（pushTry）先推：版本表 6 小时一刷、顺序变了，也先把它对清楚，不把可能已经建成的任务晾在 PikPak 上 */
  const pt = r.d.pushTry;
  const v = (pt && r.d.vers.find(x => x.tid === pt.tid && !tried.has(x.tid)))
    || (r.d.again && r.d.vers.find(x => x.tid === r.d.again && !tried.has(x.tid))) || r.d.vers.find(x => !tried.has(x.tid));
  if (!v) return fail(r, r.d.vers.length ? '所有规格都试过了，没有一个能完整下完' : (r.src === 'tv' ? '影片库里还没有这一季的整季资源' : '影片库里还没有这部片的资源'), 'nores');
  if (pt && pt.tid !== v.tid) delete r.d.pushTry;          // 那个规格已经不在版本表里了 / 试过了
  /* 2.8：这一轮前面那条推送刚碰上论坛账号 / PikPak 账号层面的问题：这一条也先不推（结果一样，白花一个子请求） */
  if (c.memo.lbHold){ r.d.wait = 'hold'; r.note = c.memo.lbHold + '，等它恢复（不换规格）'; r.next = t + LIMIT.pushHold; return; }
  if (!slotFree(c, 'pk')){
    r.d.wait = 'pk';
    r.note = '排队：PikPak 同时云下载已满（' + c.slots.pk.used + ' / ' + c.slots.pk.max + '），轮到就推送';
    r.next = t + 2 * MIN;
    return;
  }
  /* 3.4：PikPak 剩的装不下就先不推（流量用完时传不走，会越堆越满） */
  const tight = await pkRoom(c, v.mb);
  if (tight){ r.d.wait = 'pkspace'; r.note = tight; r.next = t + 15 * MIN; return; }
  delete r.d.wait;
  /* 剧集推进剧集区（2.6，/auto/ram2）：传输 Worker 认得 sub、片库也说它读这个文件夹（2.8，tvSubFor）才这么放，
     不然照旧放 /auto（之后的调用都按推送时记下的 r.d.sub 走：片库后来升级了，已经推了的也不挪）。
     2.8 复查：上一次推这个规格结果不明（pushTry）→ 照上一次推的那个区再推（pushSubAgain），带 check 才认领得到；新推的才重新决定 */
  const again = r.src === 'tv' && r.d.pushTry && r.d.pushTry.tid === v.tid ? r.d.pushTry : null;
  let sub = r.src !== 'tv' ? '' : again ? await pushSubAgain(c, again) : await tvSubFor(c), parent = '';
  if (sub){
    try { parent = await tvFolder(c, sub); }
    catch (e){
      if (folderGone(e)) throw e;          // 2.8：/auto 被删了，列它回 404 gone（lb() 已经清掉缓存的编号）：下一次重新找 / 建，不退回 /auto
      if (e.budget || e.circuit || e.busy || transientErr(e)) throw e;
      await clog(c, r.id, '剧集区 /' + (c.env.AUTO_DIR || 'auto') + '/' + sub + ' 建不了（' + String(e.message).slice(0, 80) + '），这一季照旧放 /' + (c.env.AUTO_DIR || 'auto'));
      sub = '';
    }
  }
  if (!sub) parent = await autoFolder(c);
  /* 2.8 推送幂等（影片库 v7.2）：上一次这个规格结果不明（pushTry）→ 带 check: 1，影片库先在任务列表里找，找到就认领（adopted）。
     影片库 v7.2 按它自己记下的任务编号、它重新从帖子里取的 info hash 和名字去找，不看这边带的 btih（2.8 复查：以前这里写成
     「按这边带的 btih 找」，不对）；btih 照样带上，不碍事。
     deadlineMs 比这边等它的 40 秒短：它快到点就不再去建任务，回「稍后再推」。老版本影片库不认这几个字段，照旧推 */
  const check = !!(r.d.pushTry && r.d.pushTry.tid === v.tid);
  const item = { tid: v.tid, name: r.title || '', ...(check ? { check: 1, ...(r.d.pushTry.btih ? { btih: r.d.pushTry.btih } : {}) } : {}) };
  let j;
  try { j = await lb(c, '/api/pikpush?src=' + r.src, { method: 'POST', body: JSON.stringify({ parent, items: [item], deadlineMs: LIMIT.pushDeadline, ...(check ? { check: 1 } : {}) }) }); }
  catch (e){
    /* 文件夹不在了（v7.2：404 gone，整批没推）：缓存的文件夹编号 lb() 已经清掉了，下一次重新找 / 建（照旧算这一步出错一次，一直这样 20 次停下） */
    if (folderGone(e)){ await clog(c, r.id, '影片库说 PikPak 上的文件夹不在了：清掉缓存的文件夹编号，下一次重新找 / 建'); throw e; }
    /* 超时、断线、5xx：请求可能已经到了影片库、任务可能建成了 → 记下，下一次带 check。409（闸门忙）、预算、熔断：没发出去 / 没推。
       2.8 复查：5xx 带 pk（影片库的 pkResp：503 登录不上 / 要验证码 / 冷却中，502 PikPak 连不上）不记 —— 影片库只在 pkPush
       一开头登录那一下把它抛出来，任务还没建；记了的话恢复以后每次推都带 check，影片库要先列一遍任务（又一个 PikPak 调用、
       至少 9 秒），闸门挤的时候更容易回「来不及，稍后再推」 */
    if (e.net && !pkSide(e)) notePush(r, v, '', sub);
    /* 503（v7.2：PikPak 登录不上、要验证码、登录冷却中）：依赖出了问题，原地等，不烧规格、不算出错次数 */
    if (e.status === 503) return pushHold(c, r, lbHoldWhy(e));
    throw e;
  }
  /* 2.8 复查：按 tid 找这一部的结果（影片库每一版都回 tid）。以前拿 items[0]，回包是空的 / 读到一半断了 / 半截 JSON（readJSON 给 {}）
     就成了「这个规格推不了、未知原因」：烧掉规格、下一轮推下一个 —— 那边其实建成了的话，就是两个云下载任务，头一个没人管 */
  const it = (Array.isArray(j.items) ? j.items : []).find(x => x && String(x.tid) === String(v.tid)) || null;
  if (it && it.ok){
    /* adopted（上一次结果不明时其实建成了）/ dedup（影片库记着建成了）：和推成一样往下走 */
    const how = it.adopted ? '（认领了上一次结果不明时建成的任务，没有新建）' : it.dedup ? '（影片库认出上一次已经建成，没有新建）' : '';
    delete r.d.pushTry;
    if (c.slots) c.slots.pkBytes = (c.slots.pkBytes || 0) + (Number(v.mb) || 0) * 1048576;
    r.d.cur = v; r.d.task = it.task || ''; r.d.file = it.file || ''; r.d.fname = it.fileName || it.name || '';
    if (sub) r.d.sub = sub; else delete r.d.sub;
    r.d.acct = acctOf(c.cfg); delete r.d.again;      // 3.4.1
    await clog(c, r.id, '已推送到 PikPak' + how + '：' + v.t);
    return go(r, 'download', '已推送到 PikPak，等云下载开始');
  }
  /* 整批停下：论坛账号（v7.2 带 forum: 1）/ PikPak 账号（空间满、次数用完、登录不上）层面的问题。这几部都标 held，没推 */
  if (j.stop) return pushHold(c, r, (j.forum ? '影片库的论坛账号出了问题：' : '影片库推不了：') + String(j.stop).slice(0, 100));
  /* 2.8 复查：2xx 可是回包里没有这一部的结果（没有 items、没有这个 tid、没写 ok）= 推没推成不知道：和 unsure 一样记下 pushTry，
     3 分钟后带 check 再推同一个规格，不烧规格。只有影片库明说 ok: 0、又不是 retry 才算这个规格推不了 */
  if (!it || it.ok == null){
    notePush(r, v, (it && it.btih) || '', sub);
    r.note = '影片库的回包不完整，推没推成不知道（下一次先核对 PikPak 的任务列表），稍后再试';
    r.next = t + 3 * MIN;
    return;
  }
  if (it.retry){
    /* unsure（v7.2）：建任务那一下结果不明，下一次带 check 先核对 */
    if (it.unsure) notePush(r, v, it.btih, sub);
    r.note = (it.err || '影片库这会儿推不了') + (it.unsure ? '（结果不明，下一次先核对 PikPak 的任务列表）' : '') + '，稍后再试';
    r.next = t + 3 * MIN;
    return;
  }
  r.d.tried = [...tried, v.tid];
  delete r.d.pushTry;
  /* 3.0：帖子里根本没有种子 / 磁力：记下来，别的请求不再推它 */
  if (NO_TORRENT.test(String(it.err || ''))) await markBad(c, r.src, v.tid, it.err);
  await clog(c, r.id, '推不了 ' + v.t + '：' + (it.err || '未知原因'));
  r.note = '这个规格推不了，换下一个';
  r.next = t;
}
/* ── 没有种子的帖子（3.0）：tj_kv 的 bad:tid = { 'movie:123': { at, why } }，记 7 天、最多 3000 个；一轮只读一次 ── */
const NO_TORRENT = /没有种子|没有磁力|种子附件|no (torrent|magnet)/i;
const badKey = (src, tid) => src + ':' + tid;
async function badTids(c){
  if (c.memo.bad) return c.memo.bad;
  const m = (await kvGet(c.env, 'bad:tid').catch(() => null)) || {};
  const t = now();
  for (const k of Object.keys(m)) if (!m[k] || t - (m[k].at || 0) > LIMIT.badTidAge) delete m[k];
  return (c.memo.bad = m);
}
async function markBad(c, src, tid, why){
  const m = await badTids(c);
  m[badKey(src, tid)] = { at: now(), why: String(why || '').slice(0, 60) };
  const keys = Object.keys(m);
  if (keys.length > LIMIT.badTidMax) keys.sort((a, b) => m[a].at - m[b].at).slice(0, keys.length - LIMIT.badTidMax).forEach(k => delete m[k]);
  await kvPut(c.env, 'bad:tid', m).catch(() => {});
}
/** 推送结果不明（2.8）：记下这个规格和 info hash，下一次推它带 check: 1（影片库先在任务列表里找，找到就认领）。
    btih 照样带上，影片库 v7.2 不看它（按自己记下的任务编号、重新从帖子里取的 info hash 和名字找）。
    sub（2.8 复查）= 这一次推到了哪个区（'' = /auto）：下一次照它推回同一个 parent（pushSubAgain） */
function notePush(r, v, btih, sub){
  const p = r.d.pushTry && r.d.pushTry.tid === v.tid ? r.d.pushTry : null;
  r.d.pushTry = { tid: v.tid, btih: String(btih || (p && p.btih) || '').slice(0, 80), sub: sub || '', at: now() };
}
/** 影片库回的 5xx 带 pk（2.8 复查）：是影片库 pkResp 回的 PikPak 的错。推送时只会在 pkPush 一开头登录那一下出来，任务还没建 */
const pkSide = (e) => !!(e && e.lb && e.status >= 500 && e.body && e.body.pk);
/** 影片库 503（PikPak 登录不上 / 要验证码 / 冷却中）写给面板的原因 */
function lbHoldWhy(e){
  const b = e.body || {};
  return (b.auth || b.captcha ? '影片库那边 PikPak 登录不上' : '影片库那边暂时推不了') + '（' + String(b.error || e.message).replace(/^影片库：/, '').slice(0, 80) + '）';
}
/** 论坛账号 / PikPak 账号层面的问题（2.8）：依赖出了问题 —— 原地等，不烧规格、不算出错次数；这一轮后面排队的也不再去推。
    2.9 复查：排队中的记下 r.d.wait = 'hold'（和等 PikPak 位子的 'pk' 同一个字段，换规格时一起忘掉）。原因 = 凑批要分得清
    「10 分钟后再推一次」是账号坏了（一时推不了，不等它）还是普通的排队（从推送起算 arriveLead）；只看 next 分不清。
    2.8 的凑批不看它（关了智能凑批照旧），只是 data 里多一个字段 */
function pushHold(c, r, why){
  if (r.stage === 'queued') r.d.wait = 'hold';
  c.memo.lbHold = why;
  r.note = why + '，等它恢复（不换规格）';
  r.next = now() + LIMIT.pushHold;
}

async function stDownload(c, r){
  const t = now();
  const tasks = await pkTasks(c);
  const task = r.d.task ? tasks.get(String(r.d.task)) : null;
  if (task){
    if (task.phase === 'PHASE_TYPE_ERROR') return drop(c, r, 'PikPak 云下载失败' + (task.message ? '（' + String(task.message).slice(0, 60) + '）' : ''));
    if (task.file_id && !r.d.file) r.d.file = String(task.file_id);
    if (task.file_name) r.d.fname = String(task.file_name);
    const p = clamp((Number(task.progress) || 0) / 100, 0, 1);
    if (r.d.pmax == null || p > r.d.pmax + 0.001){ r.d.pmax = p; r.d.pat = t; }
    r.pct = p;
    if (!(r.d.pmax > 0) && t - r.since > LIMIT.dlZero) return drop(c, r, '云下载 1 小时还是 0%（多半是死种）');
    if (t - (r.d.pat || r.since) > LIMIT.dlStall) return drop(c, r, '云下载 2 小时没有进度');
    if (t - r.since > LIMIT.dlMax) return drop(c, r, '云下载 12 小时还没完成');
    r.note = 'PikPak 云下载 ' + Math.round(p * 100) + '%';
    /* 快下完的看勤一点，刚开始的慢慢看（省子请求） */
    r.next = t + (p > 0.9 ? 1 : p > 0.5 ? 2 : 3) * MIN;
    return;
  }
  /* 不在进行中的任务里：要么下完了，要么没了 —— 看文件 */
  if (!r.d.file){
    /* 推送时 PikPak 没回文件编号：按名字在 /auto（剧集在 /auto/ram2）里找 */
    const hit = await kidFind(c, await homeOf(c, r), r.d.fname);
    if (!hit){
      if (t - r.since > 30 * MIN) return drop(c, r, '找不到云下载的任务和文件');
      r.next = t + 2 * MIN; return;
    }
    r.d.file = String(hit.id);
  }
  const f = await pkFile(c, r.d.file, async () => [await homeOf(c, r)]);
  if (!f && t - r.since < 10 * MIN){ r.next = t + MIN; return; }     // 刚推送，文件还没建出来
  if (!f || f.trashed) return lostSrc(c, r, '云下载的文件不见了');
  if (f.phase && f.phase !== 'PHASE_TYPE_COMPLETE'){
    if (f.phase === 'PHASE_TYPE_ERROR') return drop(c, r, 'PikPak 云下载失败');
    if (t - r.since > LIMIT.dlMax) return drop(c, r, '云下载 12 小时还没完成');
    r.next = t + MIN; return;
  }
  r.d.fname = String(f.name || r.d.fname || '');
  r.d.fkind = f.kind === 'drive#folder' ? 'dir' : 'file';
  r.d.bytes = Number(f.size) || 0;
  await clog(c, r.id, 'PikPak 云下载完成：' + r.d.fname);
  /* 3.0：名字里有 rclone 会转写的字符（全角 ：？｜ 这些、开头结尾的空格、结尾的点）先改掉，不然传输 Worker 找不到这个文件夹 */
  r.d.fname = await pkSafeName(c, r, r.d.file, r.d.fname);
  go(r, r.src === 'tv' ? 'check' : 'clean');
}

/** 清洗 / 改名好了去哪儿（2.6）：开着批量传输、传输 Worker 会批量（或者这会儿还不知道）→ ready 等凑批；
    关了、传输 Worker 是老版本 → 照旧直接传（copy，追踪码在那一步加） */
async function afterPrep(c){
  if (c.cfg.batch === false) return 'copy';
  const caps = await tfCaps(c);
  return caps.known && !caps.batch ? 'copy' : 'ready';
}

/** 电影：最大的视频移到 /auto，原文件夹进回收站。
    2.7：下下来的是文件夹时，挪之前先记下 r.d.file = 挑中的视频、r.d.junk = 原文件夹（这一轮后面哪一下被掐，advance 照样把它们存下），
    然后和「下下来的就是单个视频」走同一条路：不在 /auto 才挪、读回名字、删原文件夹。下一轮从这个视频接着做（已经在 /auto 就不再挪），
    不会再去原文件夹里找（以前那样找 →「文件夹里没有视频」→ 换规格，挪出来的视频留在 /auto 没人管） */
async function pkInTree(c, id, home, junk){
  const f = (await kidList(c, home)).find(x => String(x.id) === String(id));
  if (f) return f;
  const g = (await pkWalk(c, String(junk))).find(x => x.id === String(id));
  return g ? { id: g.id, name: g.name, kind: 'drive#file', parent_id: g.parent, size: g.size } : null;
}
async function stClean(c, r){
  const to = await afterPrep(c);                  // 先定下去哪儿（可能问一次传输 Worker；放在挪文件之前，中途被掐下一轮也能重入）
  const parent = await autoFolder(c);
  /* 3.4：流量用完时从列表里找：已经挪到 /auto 的在 /auto；挑中了还没挪走的在原文件夹里（往下翻） */
  let f = r.d.junk && await pkTraffic(c) ? await pkInTree(c, r.d.file, parent, r.d.junk) : null;
  if (!f) f = await pkFile(c, r.d.file, [parent]);
  if (!f || f.trashed) return lostSrc(c, r, '云下载的文件不见了');
  let walked = 0;
  if (f.kind === 'drive#folder'){
    const files = await pkWalk(c, String(f.id));
    const vids = files.filter(x => VIDEO_RE.test(x.name) && !SAMPLE_RE.test(x.name)).sort((a, b) => b.size - a.size);
    if (!vids.length) return drop(c, r, '文件夹里没有视频');
    const big = vids[0];
    r.d.junk = String(f.id); r.d.file = String(big.id);
    walked = files.length;
    f = { id: big.id, name: big.name, kind: 'drive#file', parent_id: big.parent, size: big.size };   // 列目录时拿到的，省一次读
  }
  if (!VIDEO_RE.test(f.name || '')) return drop(c, r, '下下来的不是视频文件');
  if (String(f.parent_id || '') !== parent){ await pkMove(c, [String(f.id)], parent); if (c.memo.kids) c.memo.kids.delete(parent); }
  const moved = (await pkFile(c, String(f.id), [parent])) || f;
  r.d.item = String(moved.name || f.name); r.d.kind = 'file'; r.d.bytes = Number(moved.size) || Number(f.size) || 0;
  r.d.item = await pkSafeName(c, r, String(f.id), r.d.item);          // 3.0：见 pkSafeName
  if (r.d.junk){
    /* 删原文件夹：预算用完、熔断、PikPak 抖了 → 往上抛，下一轮再删（视频已经在 /auto，不会再挪）；别的错写进日志接着走 */
    await pkTrash(c, [r.d.junk]).catch(e => { keepTrying(e); return clog(c, r.id, '原文件夹没删掉：' + e.message); });
    delete r.d.junk;
  }
  await clog(c, r.id, walked ? '清洗完成：' + r.d.item + '（' + walked + ' 个文件里最大的）' : '电影文件：' + r.d.item);
  return go(r, to);
}

/* ── 3.0 名字和「文件夹找不到」──
   线上 3 条剧集停在「整理并核对整季一直出错：传输：error in ListJSON: directory not found」。整理、核对整季走的是 VPS 上
   rclone 的原生 pikpak 后端（pikpak:auto/ram2/<名字>），rclone 给 PikPak 的名字做转写：ASCII 的 : ? * " < > | \ 存成全角，
   原本就是全角的 ：？＊＂＜＞｜＼／ 前面要加 ‛，开头结尾的空格、结尾的点也换成别的字。名字里本来就有这些字符（中文帖子名常见全角冒号、竖线）
   时，原样交给 rclone 就去找一个不存在的名字。所以：
   · 下完先把名字改成两边都不转写的（pkSafeName：全角 / 半角的 ：| \ / 换成 -，？＊＜＞ 去掉，引号换成 '，去掉控制字符、开头结尾的空格和结尾的点）
   · 传输还是说找不到（healMissing）：按文件编号问 PikPak 它在哪、叫什么 —— 不见了换规格；名字不对 / 不安全改过来；
     不在该在的文件夹挪回去；名字、位置都对还找不到（PikPak 允许同名文件夹，/auto 下面可能有两个 ram2，rclone 找的是另一个）
     → 剧集挪回 /auto、不放剧集区；再不行等列表同步。同一个规格最多纠正 4 次，然后换规格；因为这个换掉 2 个规格就判失败 dir_missing */
const RC_SWAP = { '/': '-', ':': '-', '：': '-', '|': '-', '｜': '-', '\\': '-', '＼': '-', '／': '-', '"': "'", '＂': "'", '‛': "'",
                  '?': '', '？': '', '*': '', '＊': '', '<': '', '＜': '', '>': '', '＞': '' };
const RC_BAD = /[/:：|｜\\＼／"＂‛?？*＊<＜>＞\u0000-\u001F\u007F\u2400-\u241F]/g;
function safeName(name){
  const s0 = String(name || '');
  const s = s0.replace(RC_BAD, ch => RC_SWAP[ch] ?? '').replace(/ {2,}/g, ' ').replace(/^\s+|[\s.]+$/g, '');
  return s || s0;
}
/** 名字不安全就在 PikPak 上改掉，回改好的名字（改不成就照原名，写日志；预算用完、PikPak 抖了往上抛，下一轮再来） */
async function pkSafeName(c, r, id, name){
  const want = safeName(name);
  if (!id || want === name) return name;
  const home = () => homeOf(c, r);
  try { await pkRename(c, id, want, home); }
  catch (e){ if (mustWait(e)) throw e; await clog(c, r.id, '名字里有传输认不得的字符，想改成 ' + want + ' 没改成（' + String(e.message).slice(0, 60) + '），照原名'); return name; }
  if (c.memo.kids) c.memo.kids.clear();
  const back = await pkFile(c, id, async () => [await home()]).catch(e => { if (e.budget) throw e; return null; });
  const got = String((back && back.name) || want);
  if (c.memo.kids) c.memo.kids.clear();
  await clog(c, r.id, '名字里有传输认不得的字符，改名：' + name + ' → ' + got);
  return got;
}
/** 传输 Worker 说这个文件夹找不到（rclone directory not found；不是作业没了、不是 VPS 坏了） */
const dirMissing = (e) => !!(e && e.tf && !e.budget && !e.circuit && !transientErr(e) && srcGone(e.message));
/** 能用 PikPak 接口查这一条吗：要有文件编号、填了 PikPak 账号 */
const canHeal = (c, r) => !!(r.d.file && c.cfg.pkUser && c.cfg.pkPass);
async function healMissing(c, r, e){
  const t = now(), why = String(e.message || '').replace(/^传输：/, '').slice(0, 80);
  r.d.miss = (r.d.miss || 0) + 1;
  if (r.d.miss > LIMIT.missMax) return missDrop(c, r, '传输一直找不到这个文件夹（' + why + '）');
  const home = await homeOf(c, r);
  const f = await pkFile(c, r.d.file, [home]);
  if (!f || f.trashed) return missDrop(c, r, '下下来的文件夹在 PikPak 上不见了');
  const name = String(f.name || '');
  /* 改名那一步：其实已经改成新名字了 */
  if (r.stage === 'rename' && r.d.newname && name === r.d.newname && String(f.parent_id || '') === home){
    await clog(c, r.id, '传输说原名找不到（' + why + '），PikPak 上已经是新名字 ' + name + '：上一次其实改完了');
    r.d.fname = name; return renamed(c, r);
  }
  const safe = await pkSafeName(c, r, r.d.file, name);
  if (safe !== r.d.fname){
    await clog(c, r.id, '传输说找不到 ' + r.d.fname + '（' + why + '）：PikPak 上它叫 ' + safe + '，改用这个名字');
    r.d.fname = safe;
    if (r.stage === 'rename'){ r.d.job = 0; delete r.d.newname; }
    r.note = '名字对上了，马上再试'; r.next = t;
    return;
  }
  if (String(f.parent_id || '') !== home){
    await pkMove(c, [String(r.d.file)], home);
    if (c.memo.kids) c.memo.kids.clear();
    await clog(c, r.id, '传输说找不到 ' + r.d.fname + '（' + why + '）：它不在 /' + (c.env.AUTO_DIR || 'auto') + (r.d.sub ? '/' + r.d.sub : '') + ' 里，挪回去');
    r.note = '挪回该在的文件夹了，马上再试'; r.next = t + MIN;
    return;
  }
  /* 名字、位置都对，rclone 还是找不到。剧集区先看 /auto 下面是不是有两个 ram2（PikPak 允许重名，rclone 找的是另一个）→ 这一季挪回 /auto */
  if (r.d.sub){
    const auto = await autoFolder(c);
    const twins = (await pkChildren(c, auto).catch(x => { if (x.budget) throw x; return []; })).filter(x => x.name === r.d.sub && x.kind === 'drive#folder').length;
    if (twins > 1){
      await pkMove(c, [String(r.d.file)], auto);
      if (c.memo.kids) c.memo.kids.clear();
      await clog(c, r.id, '传输说找不到 ' + r.d.fname + '（' + why + '），可 PikPak 上它就在剧集区（/' + (c.env.AUTO_DIR || 'auto') + ' 下面有 ' + twins + ' 个叫 ' +
        r.d.sub + ' 的文件夹，rclone 找的是另一个）：这一季挪回 /' + (c.env.AUTO_DIR || 'auto') + '，不放剧集区');
      delete r.d.sub;
      r.note = '挪回 /' + (c.env.AUTO_DIR || 'auto') + ' 了，马上再试'; r.next = t + MIN;
      return;
    }
  }
  /* 没有同名的剧集区：PikPak 接口（这边和影片库用的账号）看得到，VPS 上 rclone 的 pikpak: 远端看不到 = 多半是两边登的不是同一个 PikPak 账号
     （线上实测：控制台换了 PikPak 账号，webdav: 换了、pikpak: 还登着旧号）；也可能是 rclone 那边的列表还没同步。
     这是环境问题，不是资源问题：不换规格、不挪文件，原地等（5、10、20、30 分钟…），面板 / 控制台看得到 hold: pk_mismatch；
     远端修好了下一次就过。等了 LIMIT.mmMax 次（约 3 小时）还不行才失败 pk_mismatch */
  r.d.miss--;                      // 不算「纠正」的次数，不会因为这个换规格
  r.d.mm = (r.d.mm || 0) + 1;
  const MM = 'VPS 上 rclone 的 pikpak: 远端看不到这个文件夹，PikPak 上它的名字、位置都对：多半是 pikpak: 远端和这边登的不是同一个 PikPak 账号';
  if (r.d.mm > LIMIT.mmMax){ await clog(c, r.id, MM + '（' + why + '），等了 ' + LIMIT.mmMax + ' 次还不行，停下'); return fail(r, MM + '（' + why + '）', 'pk_mismatch'); }
  const w = Math.min(30, 5 * 2 ** (r.d.mm - 1)) * MIN;
  r.d.wait = 'hold';
  r.note = MM + '，' + durText(w) + '后再试（不换规格）';
  r.next = t + w;
  await clog(c, r.id, '传输说找不到 ' + r.d.fname + '（' + why + '）。' + MM + '（或者 rclone 的列表还没同步）：' + durText(w) + '后再试（第 ' + r.d.mm + ' / ' + LIMIT.mmMax + ' 次，不换规格）');
}
/** 「文件夹找不到」纠正不过来：换规格；已经因为这个换掉 2 个了 = 系统问题，判失败 dir_missing（不把规格烧光、误报成没资源） */
async function missDrop(c, r, why){
  r.d.missDrops = (r.d.missDrops || 0) + 1;
  if (r.d.missDrops > LIMIT.missDrops){ await clog(c, r.id, why + '：已经因为这个换过 ' + LIMIT.missDrops + ' 个规格，停下'); return fail(r, why, 'dir_missing'); }
  return drop(c, r, why);
}

/** 剧集：整理（删广告垃圾）→ 核对整季。3.0：传输说文件夹找不到 → healMissing（以前算出错，20 次后失败） */
async function stCheck(c, r){
  try { return await stCheckRun(c, r); }
  catch (e){ if (dirMissing(e) && canHeal(c, r)) return healMissing(c, r, e); throw e; }
}
async function stCheckRun(c, r){
  const t = now();
  if (r.d.fkind !== 'dir') return drop(c, r, '下下来的是单个文件，不是整季');
  const dir = r.d.fname;
  if (!r.d.org){
    const o = await tf(c, 'organize', withSub(r, { dir }));
    r.d.orgN = (r.d.orgN || 0) + 1;
    if ((o.deleted || []).length) await clog(c, r.id, '整理：删了 ' + o.deleted.length + ' 个垃圾文件');
    /* 911：一次最多删 40 个、45 秒以后不开新的删除，没删完的回 left（每次都重新列，再叫一次是安全的）。
       还有剩的：r.d.org 先不记，下一轮再整理（一个规格最多 3 次），删完 / 到次数了才往下核对。老版本不回 left，照旧整理一次 */
    const left = Number(o.left) || 0;
    if (left > 0 && r.d.orgN < LIMIT.orgMax){
      r.note = '整理：还有 ' + left + ' 个垃圾文件没删完，下一轮接着删'; r.next = t;
      return;
    }
    if (left > 0) await clog(c, r.id, '整理了 ' + r.d.orgN + ' 次还剩 ' + left + ' 个垃圾文件没删掉，照常核对');
    r.d.org = 1;
  }
  let total = (r.d.cur && r.d.cur.total) || r.d.want || 0;
  if (!total){
    if (r.d.tmdbTotal == null){ const a = await airedCount(c, r.tmdb, r.season || 1); r.d.tmdbTotal = a ? a.aired : 0; r.d.tmdbAll = a ? a.total : 0; }
    total = r.d.tmdbTotal || 0;
  }
  const v = await tf(c, 'check', withSub(r, { dir, total }));
  r.d.check = { k: v.k, total: v.total || 0, vids: v.vids || 0, miss: (v.miss || []).slice(0, 30) };
  if (Number(v.bytes) > 0) r.d.bytes = Number(v.bytes);          // 3.2：剧集多大（挑 Dropbox 目标用；PikPak 上文件夹的大小常是 0）
  r.pct = 0.5;
  if (v.k === 'ok' || v.k === 'unsure'){
    await clog(c, r.id, '整季核对：' + (v.k === 'ok' ? '完整' : '文件数够（集号没全认出）') + '，' + v.vids + ' 个视频 / 共 ' + (v.total || total) + ' 集');
    return go(r, 'rename');
  }
  if (v.k === 'busy'){
    r.d.busySince = r.d.busySince || t;
    if (t - r.d.busySince > LIMIT.busyMax) return drop(c, r, '文件夹里一直有没下完的分段文件');
    r.note = '还有没下完的分段文件，稍等'; r.next = t + 2 * MIN; return;
  }
  if (v.k === 'short') return drop(c, r, '不完整：缺第 ' + (v.miss || []).slice(0, 8).join('、') + ((v.miss || []).length > 8 ? ' 等' : '') + ' 集');
  if (v.k === 'nonvid' || v.k === 'bare') return drop(c, r, '文件夹里没有认得出集号的视频');
  /* skip：标题写着还在连载，或者总集数无从得知 */
  if (v.ongoing) return drop(c, r, '标题写着还在连载，不是整季');
  if (!total && v.vids > 0){
    await clog(c, r.id, '标题和 TMDB 都给不出总集数，按 ' + v.vids + ' 个视频收下');
    return go(r, 'rename');
  }
  return drop(c, r, '核对不了整季（' + v.k + '）');
}

async function stRename(c, r){
  const t = now();
  if (!r.d.job){
    let j;
    try { j = await tf(c, 'rename', withSub(r, { dir: r.d.fname, tpl: c.cfg.tpl, lang: c.cfg.lang, grp: c.cfg.grp,
                                                 ...(r.src === 'tv' && r.season > 0 ? { season: r.season } : {}) }, true)); }
    catch (e){
      /* 上一次改名其实做完了、只是作业记录丢了（VPS 重启）：原名不在了。
         2.8 复查：只在上一个作业可能已经挪过（renameMayMoved）时才这么认；第一个作业就报原名找不到 = 原名本来就不在，往上抛照常算出错 */
      if (r.d.newname && renameMayMoved(r) && !transientErr(e) && !e.circuit && !e.budget && srcGone(e.message)){
        await clog(c, r.id, '重发改名报原名找不到（' + String(e.message).slice(0, 80) + '）：上一次其实已经改完了，用新名字 ' + r.d.newname);
        r.d.fname = r.d.newname; return renamed(c, r);
      }
      /* 910：发行名在 PikPak 上已经有一个了（以前的请求留下的）。不去合并两个文件夹，照原名传（追踪码会让名字不撞） */
      if (e.status === 409 && e.body && e.body.exists){
        await clog(c, r.id, '发行名 ' + (e.body.name || '') + ' 在 PikPak 上已经有了，照原名传');
        r.d.newname = r.d.fname; return renamed(c, r);
      }
      /* 3.0：原名找不到（第一个作业、不是挪完了的那种）：按文件编号问 PikPak 它到底叫什么、在哪 */
      if (dirMissing(e) && canHeal(c, r)) return healMissing(c, r, e);
      throw e;
    }
    if (j.same){ r.d.newname = r.d.fname; return renamed(c, r); }
    /* 910：上一次其实已经改完了（原名不在、发行名在），jobid 只是确认用的 stat（2.7：不再当作业去问、等 20 秒以上） */
    if (j.done){ r.d.newname = j.name || r.d.newname || r.d.fname; return renamed(c, r); }
    r.d.job = j.jobid; r.d.newname = j.name; r.d.rb = 0; r.d.rbAt = t;
    r.note = '改名为 ' + j.name; r.next = t + 20000;
    return;
  }
  const s = await jobStatus(c, r.d.job);
  if (s.missing){
    /* VPS 重启过，作业没了：重新发一次改名（原名已经不在 = 其实改完了，上面那个分支会接住） */
    r.d.job = 0; r.d.lost = (r.d.lost || 0) + 1; r.d.rre = 1;
    await clog(c, r.id, '改名作业没了（VPS 重启过？），重来');
    if (r.d.lost > LIMIT.lostMax) return park(c, r, '改名作业一直丢（VPS 反复重启）', 'vps', () => { r.d.lost = 0; });
    r.next = t; return;
  }
  if (!s.finished){
    if (s.bytes > (r.d.rb || 0)){ r.d.rb = s.bytes; r.d.rbAt = t; }
    if (t - (r.d.rbAt || r.since) > LIMIT.renameStall){
      await stopJob(c, r.d.job);
      r.d.job = 0; r.d.rtries = (r.d.rtries || 0) + 1; r.d.rre = 1;
      await clog(c, r.id, '改名 ' + Math.round(LIMIT.renameStall / MIN) + ' 分钟没有进展，停掉重来');
      if (r.d.rtries >= 3) return renameGiveUp(c, r, '改名一直没有进展');
      r.next = t + MIN; return;
    }
    r.pct = s.total ? clamp(s.bytes / s.total, 0, 1) : 0.5; r.next = t + 30000; return;
  }
  r.d.job = 0;
  if (!s.success){
    if (CUT.test(String(s.error || '')) && cutFree(c, r)){ r.d.rre = 1; r.note = '改名作业被停了，马上再来'; r.next = t + MIN; return; }      // 3.5.1
    if (PK_TRAFFIC.test(String(s.error || ''))){ await pkTrafficMark(c, s.error, 'rclone'); r.d.rre = 1; return trafficWait(c, r); }   // 3.4
    /* 2.8：作业失败、报原名找不到，而新名字已经记下了 = 上一次其实挪完了（909 / 910 那条路：作业丢了以后重发改名，
       真 rclone 的 _async sync/move 当场回作业号，原来的已经不在 → 作业跑完是 directory not found）。用新名字往下走，
       不再重试 3 次判死（文件在 PikPak 新名字底下没人管）。
       2.8 复查：r.d.newname 在第一个作业开的时候就记下了，以前第一个作业就报找不到（原名本来就不在：911 先看一眼也没看成、
       910 的 sync/move 那条路）也认新名字 —— 拿一个不存在的文件夹去加追踪码、传、核对，几个小时后报一个不相干的错，
       真的文件夹留在 PikPak 上。现在只在上一个作业可能已经挪过（renameMayMoved：丢了、卡住停掉了、跑完是别的失败）时才认；
       不然照 2.7 算一次改名出错，3 次判死，原因写着原名找不到 */
    if (r.d.newname && renameMayMoved(r) && srcGone(s.error)){
      await clog(c, r.id, '改名作业报原名找不到（' + String(s.error).slice(0, 80) + '）：上一次其实已经改完了，用新名字 ' + r.d.newname);
      r.d.fname = r.d.newname; return renamed(c, r);
    }
    /* 3.0：第一个作业就报原名找不到（原名本来就不在）：按文件编号问 PikPak 它到底叫什么、在哪，不再白白重试 3 次判死 */
    if (srcGone(s.error) && canHeal(c, r)) return healMissing(c, r, err('传输：' + (s.error || 'directory not found'), { tf: 1, status: 404 }));
    /* 跑完是别的失败（没权限、中途断了…）：可能已经挪了一部分 / 挪完了，下一次重发再报原名找不到就认新名字 */
    if (!srcGone(s.error)) r.d.rre = 1;
    r.d.rtries = (r.d.rtries || 0) + 1;
    await clog(c, r.id, '改名出错：' + (s.error || '未知'));
    if (r.d.rtries >= 3) return renameGiveUp(c, r, '改名失败：' + String(s.error || '').slice(0, 80));
    r.note = '改名出错，重试'; r.next = t + 2 * MIN; return;
  }
  return renamed(c, r);
}
/** 改名一直不成（3.0）：发行名只是个名字，不值得为它判失败 —— 按文件编号问 PikPak：文件夹还在原处、新名字的文件夹不在（没挪了一半），
    就照现在的名字往下传（和「发行名已经有了，照原名传」一样）；查不了 / 不在原处 / 可能挪了一半 → 照旧判失败（rename） */
async function renameGiveUp(c, r, why){
  if (!canHeal(c, r)) return fail(r, why, 'rename');
  const home = await homeOf(c, r);
  const f = await pkFile(c, r.d.file, [home]);
  if (!f || f.trashed) return missDrop(c, r, '改名时文件夹在 PikPak 上不见了');
  if (String(f.parent_id || '') !== home) return fail(r, why + '（文件夹也不在该在的地方了）', 'rename');
  const name = String(f.name || '');
  if (r.d.newname && r.d.newname !== name && await kidFind(c, home, r.d.newname)) return fail(r, why + '（新名字的文件夹也在，可能挪了一半）', 'rename');
  r.d.fname = r.d.newname = await pkSafeName(c, r, r.d.file, name);
  await clog(c, r.id, why + '：不按发行命名了，照 PikPak 上现在的名字传：' + r.d.fname);
  return renamed(c, r);
}
/** 原名不在了（rclone：directory not found / object not found；PikPak：file_not_found）。作业没了（job not found）不算 */
const srcGone = (m) => /not found|not_found|找不到|doesn't exist/i.test(String(m || '')) && !/\bjob\b|作业/i.test(String(m || ''));
/** 上一个改名作业可能已经挪过了（2.8 复查）：丢了（lost，VPS 重启）、卡住停掉了、跑完是别的失败（rre）。
    只有这样「原名找不到」才说明上一次挪完了；lost 也认，是因为这个版本以前存下的行没有 rre */
const renameMayMoved = (r) => !!(r.d.rre || r.d.lost > 0);
async function renamed(c, r){
  const to = await afterPrep(c);
  r.d.item = r.d.newname || r.d.fname; r.d.kind = 'dir'; r.d.job = 0;
  await clog(c, r.id, '命名：' + r.d.item);
  go(r, to);
}

/** ④ 等待凑批（2.6）：先加追踪码（同一个文件夹一轮只列一次），然后停在这儿，等凑批那一步（batchGate）一起挑走——
    不用每轮都排上。关了批量传输、传输 Worker 不会批量 → 直接去单个传输 */
async function stReady(c, r){
  if (r.d.tag === undefined) await tagItem(c, r);
  await fixHeadless(c, r);
  const caps = await tfCaps(c);
  if (c.cfg.batch === false || (caps.known && !caps.batch)) return go(r, 'copy');
  r.note = smartOn(c.cfg) ? '等待凑批（智能凑批：最多凑 ' + gateNeed(c.cfg) + ' 部，所有人加起来不够就按这会儿能凑到的几部开）'
                          : '等待凑批：清洗好的凑够 ' + gateNeed(c.cfg) + ' 部一起传';
  r.next = now() + LIMIT.readyPark;
  if (c.cfg.copyHold){ r.d.wait = 'copyhold'; r.note = holdText(c); }
  else if (r.d.wait === 'copyhold') delete r.d.wait;
  if (c.memo.rel) relWait(c, r, null);
  else if (r.d.wait === 'release') delete r.d.wait;
  if (await trafficHold(c)) trafficWait(c, r);       // 3.4：等流量恢复（恢复的那一刻一起叫醒）
}

async function stCopy(c, r){
  const t = now();
  /* 批量传输的成员（2.6）：不带自己的作业，进度由批次一起改（batchStep）；排上了也只是再停一会儿 */
  if (r.d.batch){
    const b = c.memo.batch, run = c.memo.copying;
    /* undefined = 这一轮没问成批次（batchStep 出错）：不知道传完没有，先停着，别提前去核对 */
    if (b === undefined || !run){ r.next = t + MIN; return; }
    /* 自己那一批还在 copy（不管是不是正在传的那一批：排在后面、还没开作业的也算）：接着停着 */
    if (run.has(r.d.batch)){
      /* 3.1：自己那一批有作业了（接力开的第二批）就是在传，进度由 batchStep 写，不再写「排队」 */
      const own = (c.memo.runs || []).find(x => x.id === r.d.batch);
      if (b && b.id !== r.d.batch && !(own && holdsVps(own))) r.note = '批量 #' + r.d.batch + ' 排队：等批量 #' + b.id + ' 传完再开';
      r.next = t + LIMIT.memberPark; return;
    }
    /* 那一批已经传完了，这一条没赶上一起去核对（面板刚改过它）：去核对，对不上再单个补传 */
    delete r.d.batch;
    go(r, 'verify', '批量 #' + r.bat + ' 传完了，核对两端');
    r.next = t + LIMIT.verifySettle;
    return;
  }
  /* 3.4.1 控制台的刹车（cfg.copyHold）：在传的停掉，不开新的 */
  if (c.cfg.copyHold){
    if (r.d.job){ await stopJob(c, r.d.job); burned(r); r.d.job = 0; await clog(c, r.id, '停掉传输：' + holdText(c)); }
    r.d.wait = 'copyhold'; r.note = holdText(c); r.next = t + 10 * MIN;
    return;
  }
  /* 3.3：在传的单个作业，同一部剧整组换了目标：停掉，整个文件夹传到新的（下一轮开） */
  if (r.d.job && r.d.dst){ const was = r.d.dst; await followGroup(c, r); if (r.d.dst !== was) return; }
  if (!r.d.job){
    /* 3.3.11：PikPak 给这个文件限速、在歇着的：到点再传（面板「立即」会提前叫醒） */
    if (r.d.restUntil){
      if (t < r.d.restUntil){ if (r.d.wait !== 'burn') r.d.wait = 'crawl'; r.next = r.d.restUntil; return; }
      delete r.d.restUntil;
    }
    /* 3.4：PikPak 本月下载流量用完：不开新的，等恢复（不算出错） */
    if (await trafficHold(c, r)) return trafficWait(c, r);
    /* 3.4.3：流量刚恢复：分批放行，没轮到的排着 */
    const ahead = relAhead(c, r);
    if (ahead >= 0) return relWait(c, r, ahead);
    /* 3.4.1 下载量封顶：读掉的超过这一部大小的 burnMax 倍还没传完 → 停下，等 24 小时或者人点。到点只再给一次整份的量 */
    const size = estBytes(r) || r.d.jtot || 0;
    if (size > 0 && (r.d.burn || 0) >= Math.max(LIMIT.burnMax * size * 0.99, 1073741824)){
      const read = r.d.burn;
      r.d.burn = (LIMIT.burnMax - 1) * size; r.d.burnN = (r.d.burnN || 0) + 1;
      const rest = Math.min(LIMIT.burnRest * 2 ** (r.d.burnN - 1), 7 * DAY);      // 3.5：1 → 2 → 4 → 7 天，外面一直没好也不会每天整份读一遍
      r.d.wait = 'burn'; r.d.restUntil = r.next = t + rest;
      r.note = '重下太多次：已经从 PikPak 读了 ' + gb(read) + '（这一部才 ' + gb(size) + '）还没传完，停下，' + durText(rest) + '后再试一次（或者点「现在」）';
      return clog(c, r.id, r.note);
    }
    /* 3.3.3：PikPak 要人机验证时，走原生接口的补传：上一次被拦以后 30 分钟内都不开，之后一次只放一部去试（过了就都放） */
    if (!(await trafficHold(c, r))) await slowPick(c, r);
    if (r.d.fromPk){
      const hold = await pkHold(c, t);
      /* 3.3.4：还没在原生接口被拦的这段时间里试过 WebDAV：先走一次 WebDAV（已经传过去的按大小认）；WebDAV 也打不开再回来等 */
      if (hold && !r.d.webTried && (!isSlow(c, 'webdav') || t - c.memo.slow.webdav.since > DAY)){      // 3.5.2：WebDAV 刚记成慢的不换过去；一天以后原生又走不了，就当试一次
        r.d.webTried = 1; r.d.fromPk = 0;
        await clog(c, r.id, '原生接口在等人机验证：先改走 WebDAV 试一次（已经传过去的按大小认，不重传）');
      } else if (hold){ r.d.wait = 'pkverify'; r.note = hold; r.next = t + 5 * MIN; return; }
    }
    if (!slotFree(c, 'vps', costOf(r))){
      r.d.wait = 'vps';
      const full = c.slots.vps.used >= c.slots.vps.max;
      r.note = c.slots.batch && !full ? '排队：批量 #' + c.slots.batch + ' 正在传，空出的并行路数不够（空 ' + budget(c).free + ' 路，要 ' + costOf(r) + ' 路），空出来就传'
                                      : '排队：VPS 同时传输已满（' + c.slots.vps.used + ' / ' + c.slots.vps.max + '）';
      r.next = t + 2 * MIN;
      return;
    }
    delete r.d.wait;
    /* 第一次传之前给名字加上追踪码（v2.3；2.6 起一般在 ready 那一步就加好了）：之后的传输、核对、删除、发行检查都用新名字 */
    if (r.d.tag === undefined) await tagItem(c, r);
    /* 3.3：等过空间的先再看一眼（腾出来了 / 整组换了才传）；同一部剧整组换了目标的跟过去 */
    await dstLive(c, r);
    if (r.d.spaceWait && !(await spaceRetry(c, r))) return;
    const sm1 = await spaceModel(c);
    if (sm1 && sm1.single){
      /* 3.4：只有一个目标：第一次传的看装不装得下；传过一部分的按还差多少（不知道就只看报没报过满） */
      const first = !r.d.vtries && !r.d.rode && !r.d.cstart;
      if (soloFull(sm1, first ? estBytes(r) : Number(r.d.left) || 0, r.d.cstart ? estBytes(r) : 0)) return void await spaceFull(c, r, sm1.primary);
    } else if (!sm1){
      if (((await fullMap(c))['dropbox:'] || {}).until > t) return void await spaceFull(c, r, 'dropbox:');
    } else if (sm1.held && (r.d.dst || r.d.cstart || r.d.vtries) && sm1.held[r.d.dst || sm1.primary]){
      const was = r.d.dst;                             // 定了目标的，那个目标报过满：整组换 / 等
      await spaceFull(c, r, r.d.dst || sm1.primary);
      if (r.d.dst === was) return;
    }
    await followGroup(c, r);
    /* 补传第二次起改从 PikPak 原生接口拿、只按大小判断（WebDAV 列表里没有 / 拿不到的文件；两个后端修改时间对不上）
       2.8：上一次 copy 暂时性失败、没拿到作业号（cretry）→ 带 retry: 1：传输 Worker 911 按统计组看上一次是不是其实开了、还在跑，
       在跑就接上（reused），不开第二个 rclone 作业。老版本不认 retry，照旧开 */
    const body = r.d.fromPk ? { item: r.d.item, kind: r.d.kind, from: 'pikpak', sizeOnly: 1 }
                            : { item: r.d.item, kind: r.d.kind, ...(r.d.webTried || r.d.redo ? { sizeOnly: 1 } : {}) };
    if (r.d.cretry) body.retry = 1;
    /* 3.1：传输 914 起目录收 transfers（每路和批量一样约 24 MiB 内存）：按共用预算里它占的那几路开 */
    if (r.d.kind !== 'file' && (await tfCaps(c)).xf) body.transfers = Math.min(LIMIT.dirCost, budgetOf(c.cfg));
    let j;
    /* 3.3 多个 Dropbox：第一次传之前给这一部剧挑（主 Dropbox 优先、整组一个目标、按整组的大小看装不装得下）；
       都装不下 = 等着（不算出错），面板写清楚。补传（vtries / rode）、开过传输（cstart）的没有 dst = 3.2 以前传到了主目标，照旧不带 */
    if (!r.d.dst && !r.d.vtries && !r.d.rode && !r.d.cstart){
      const sm = await spaceModel(c);
      if (sm && sm.unknown){ r.note = '还不知道各 Dropbox 剩多少，问到了再传'; r.next = t + 5 * MIN; return; }
      if (sm && !sm.single){
        const key = groupKey(r), p = placeGroup(sm, key);
        if (p.wait){ r.d.wait = 'space'; r.note = p.wait; r.next = t + 10 * MIN; c.memo.dstFull = c.memo.dstFull || p.wait; return; }
        const g0 = sm.groups.get(key), landedHere = !!(g0 && g0.landed === p.dst);
        commitPlace(sm, key, p);
        r.d.dst = p.dst; r.d.dstAt = t;
        await clog(c, r.id, '传到 ' + p.dst + (p.dst === sm.primary ? '（主 Dropbox）' : '（备用空间：' + (p.from ? '同一部剧整组从 ' + p.from + ' 换过来' : landedHere ? '同一部剧的其他季在这里' : '主 Dropbox 装不下') + '）'));
      }
    }
    try { j = await tf(c, 'copy', withDst(r, withSub(r, body))); }
    catch (e){ if (transientErr(e)) r.d.cretry = 1; throw e; }      // 超时、断线、5xx：那边可能开了，下一次带 retry
    if (!j.jobid) throw err('传输没给作业号');
    delete r.d.cretry;
    r.d.job = j.jobid; r.d.cstart = t; r.d.cb = 0; r.d.cbAt = t; r.d.pt = [t, 0];
    relTook(c, [r.id]);
    await fullTry(c, r.d.dst || await primaryOf(c));
    if (sm1 && sm1.single && c.memo.sm) c.memo.sm.pinnedOn[sm1.primary] = (c.memo.sm.pinnedOn[sm1.primary] || 0) + estBytes(r);
    if (j.reused) await clog(c, r.id, '接上了上一次其实已经开了的传输作业 #' + j.jobid + '（没再开第二个）');
    r.note = r.d.vtries ? '补传到 Dropbox' + (r.d.fromPk ? '（从 PikPak 原生接口）' : '') : '开始传输到 Dropbox'; r.next = t + 30000;
    return;
  }
  const s = await jobStatus(c, r.d.job);
  if (Number(s.total) > (r.d.jtot || 0)) r.d.jtot = Number(s.total);      // 大小没记到的（剧集）用它
  if (s.missing || s.finished) burned(r, s.bytes);
  if (!s.missing && !(s.finished && PK_TRAFFIC.test(String(s.error || '')))) await relProof(c, Number(s.bytes) || 0, s.finished && s.success, r.d.cstart);
  if (s.missing){
    /* VPS 重启过，作业没了：重新开（rclone copy 会跳过已经传完的文件） */
    r.d.job = 0; r.d.lost = (r.d.lost || 0) + 1;
    await clog(c, r.id, '传输作业没了（VPS 重启过？），从断点重开');
    if (r.d.lost > LIMIT.lostMax) return park(c, r, '传输作业一直丢（VPS 反复重启）', 'vps', () => { r.d.lost = 0; });
    r.next = t; return;
  }
  if (!s.finished){
    if (s.bytes > (r.d.cb || 0)){ r.d.cb = s.bytes; r.d.cbAt = t; }
    /* 3.3.5：原生接口在等人机验证，这一部走原生接口 15 分钟一个字节都没有 = 多半也被拦了：停掉，下一轮按 3.3.4 先走一次 WebDAV */
    if (r.d.fromPk && !(r.d.cb > 0) && t - (r.d.cstart || t) > LIMIT.nativeStall){
      if (c.memo.pkv === undefined) c.memo.pkv = await kvGet(c.env, 'pk:verify').catch(() => null);
      if (c.memo.pkv && c.memo.pkv.at){
        await stopJob(c, r.d.job);
        r.d.job = 0;
        /* 3.3.6：还拦着：被拦的时间记成现在（再等 pkProbeGap），下一轮它按 3.3.4 先走一次 WebDAV（试过了就等） */
        c.memo.pkv = { ...c.memo.pkv, at: t, rid: r.id };
        await kvPut(c.env, 'pk:verify', c.memo.pkv).catch(() => {});
        await clog(c, r.id, '原生接口在等人机验证，这一部 ' + Math.round((t - r.d.cstart) / MIN) + ' 分钟一个字节都没有：停掉' + (r.d.webTried ? '，等原生接口' : '，下一轮先改走 WebDAV 试一次'));
        r.next = t + MIN; return;
      }
    }
    /* 3.5.2：整个来源都慢：马上换另一个 / 停着等，不用等 30 分钟、歇 4 小时 */
    {
      const src = srcOf(r.d.fromPk), left = Math.max(0, (Number(s.total) || estBytes(r)) - (Number(s.bytes) || 0));
      const per = await slowSee(c, src, 'r' + r.id, costOf(r), r.d.pt, Number(s.bytes) || 0, left, r.d.cstart || t);
      if (per >= 0) r.d.pt = [t, Number(s.bytes) || 0];
      const act = slowAct(c, src, per, left);
      if (act && !(act === 'switch' && src === 'native' && r.d.webBad)){
        await stopJob(c, r.d.job); burned(r, s.bytes); r.d.job = 0;
        if (c.memo.slow.tryId === r.id){ delete c.memo.slow.tryId; await slowSave(c); }
        await clog(c, r.id, SRC_NAME[src] + ' 太慢（每个文件 ' + Math.round(per / 1024) + ' KB/s）：停掉，' + (act === 'switch' ? '换另一个来源' : '等它恢复') + '（不算出错）');
        if (act === 'hold') return trafficWait(c, r);
        r.note = '来源太慢，换另一个'; r.next = t; return;
      }
    }
    /* 3.3.11：PikPak 给这个文件限速了（线上 12-19：三部 30–78 GB 的 REMUX 反复下过以后 WebDAV 0.1 MB/s、原生 0.3 MB/s，
       别的文件照样 10 MB/s 以上；照这样要传 3–9 天，一直占着路数）：开了 crawlFor，平均和这会儿都不到 crawlSpeed、
       还要 crawlEta 以上 → 停掉，歇一阵再换另一个来源传 */
    const ran = t - (r.d.cstart || t);
    if (ran > LIMIT.crawlFor && Number(s.total) > Number(s.bytes)){
      const sp = Math.max(Number(s.speed) || 0, (Number(s.bytes) || 0) / (ran / 1000));
      if (sp < LIMIT.crawlSpeed && (s.total - s.bytes) / Math.max(sp, 1) * 1000 > LIMIT.crawlEta) return crawlRest(c, r, t, s, sp);
    }
    /* 看门狗：一直没有新字节 = 卡住了，停掉重开（copy 跳过已经传完的） */
    if (t - (r.d.cbAt || r.d.cstart || t) > LIMIT.copyStall){
      await stopJob(c, r.d.job);
      burned(r, s.bytes);
      r.d.job = 0; r.d.ctries = (r.d.ctries || 0) + 1;
      await clog(c, r.id, '传输 ' + Math.round(LIMIT.copyStall / MIN) + ' 分钟没有进展，停掉重开（第 ' + r.d.ctries + ' 次）');
      if (r.d.ctries >= LIMIT.copyTries) return park(c, r, '传输一直没有进展', 'stall', () => { r.d.ctries = 0; });
      r.next = t + MIN; return;
    }
    const p = s.total ? clamp(s.bytes / s.total, 0, 0.99) : r.pct;
    r.pct = p;
    r.note = '传输到 Dropbox ' + Math.round(p * 100) + '%' + (s.speed ? ' · ' + (s.speed / 1048576).toFixed(1) + ' MB/s' : '');
    r.next = t + MIN;
    return;
  }
  r.d.job = 0;
  if (!s.success){
    /* 3.5.1：作业是被停掉的（换号）、刚换完来源找不到：不算出错次数，一分钟后再来（还在换就等着，换完了照 3.4.5 重推） */
    if (CUT.test(String(s.error || '')) && cutFree(c, r) || swRecent(c) && srcGone(s.error)){
      await clog(c, r.id, '传输作业停了（' + String(s.error || '').slice(0, 80) + '），不算出错次数，马上再来');
      r.note = '传输作业被停了，马上再来'; r.next = t + MIN; return;
    }
    /* 3.4：PikPak 本月下载流量用完：记下，等恢复；不算出错次数、不换来源 */
    if (PK_TRAFFIC.test(String(s.error || ''))){
      await pkTrafficMark(c, s.error, 'rclone', !r.d.fromPk);
      await clog(c, r.id, '传输停了：' + trafficText(c.memo.pkt) + '（不算出错次数）');
      if (await trafficHold(c, r)) return trafficWait(c, r);
      r.note = '改走 WebDAV 接着传'; r.next = t + MIN; return;
    }
    /* 3.3.1：PikPak 要人机验证：记下（state.pkVerify，控制台据此告诉你怎么办），30 分钟后再试，不算出错次数 */
    if (PK_VERIFY.test(String(s.error || ''))){
      await pkMark(c, t, s.error, r.id);                 // 3.3.11：连着被拦的接着记 since
      await clog(c, r.id, '传输出错：' + String(s.error || '').slice(0, 160) + '（PikPak 要人机验证，30 分钟后再试，不算出错次数）');
      r.d.wait = 'pkverify';
      r.note = 'PikPak 要人机验证：用这个 PikPak 账号在 App 或网页上登录一次过验证；30 分钟后自己再试';
      r.next = t + 30 * MIN;
      return;
    }
    /* 3.3.4：等人机验证时改走 WebDAV 的那一次，WebDAV 也打不开来源 → 回原生接口排队（不算出错次数） */
    if (r.d.webTried && !r.d.fromPk && /failed to open source object/i.test(String(s.error || ''))){
      r.d.fromPk = 1; r.d.webBad = 1;
      await clog(c, r.id, 'WebDAV 也打不开（' + String(s.error || '').slice(0, 80) + '），回原生接口排队');
      r.note = '回原生接口排队'; r.next = t + 2 * MIN;
      return;
    }
    /* 3.3：Dropbox 满了（insufficient_space）、配了多个目标：整部剧换到下一个装得下的 / 等它腾出空间，不算出错次数 */
    if (SPACE_ERR.test(String(s.error || ''))){
      /* 3.4：只有一个目标也一样等着；这个目标记成满了，由短到长放一部去试（以前信剩余，每 20 分钟整份重读一遍） */
      const at = r.d.dst || await primaryOf(c);
      await clog(c, r.id, '传输停了：' + at + ' 满了（' + String(s.error || '').slice(0, 120) + '），不算出错次数');
      await fullMark(c, at);
      await spaceFull(c, r, at);
      return;
    }
    /* 3.4：Dropbox 的授权出了问题（团队令牌、令牌失效，线上 12-21 就有一阵）：不是这一部的错，等着，30 分钟 → 6 小时再试；一周还不行才判失败 */
    if (DBX_AUTH.test(String(s.error || ''))){
      const x = r.d.ext && r.d.ext.k === 'auth' ? r.d.ext : { k: 'auth', n: 0, since: t };
      const why = 'Dropbox 授权有问题（' + String(s.error).slice(0, 80) + '）';
      if (t - x.since > LIMIT.authGiveUp) return fail(r, '传输失败：' + why, 'auth');
      const w = extGap(x.n);
      r.d.ext = { ...x, n: x.n + 1 }; r.d.wait = 'auth';
      r.note = why + '：' + durText(w) + '后自己再试';
      r.next = t + w;
      return clog(c, r.id, r.note + '，不算出错次数');
    }
    r.d.ctries = (r.d.ctries || 0) + 1;
    await clog(c, r.id, '传输出错（第 ' + r.d.ctries + ' 次）：' + (s.error || '未知'));
    if (r.d.ctries >= LIMIT.copyTries){
      /* 3.0：Dropbox 满了、授权失效、来源找不到：自己再试也没用，直接失败（带原因码）；别的（VPS / rclone 抖）先自己再来 */
      const why = '传输失败：' + String(s.error || '').slice(0, 80), code = failCode(why, 'copy');
      /* 3.5 来源找不到：按文件编号问 PikPak。真没了 → 重推；改了名 → 用现在的名字；都对 → 换另一个来源再来，再不行按 VPS 出错自己再来 */
      if (code === 'dir_missing'){
        if (canHeal(c, r)){
          const f = await pkFile(c, r.d.file, async () => [await homeOf(c, r)]);
          if (!f || f.trashed) return lostSrc(c, r, '传的时候来源不见了');
          if (f.name && f.name !== r.d.item){
            await clog(c, r.id, '来源在 PikPak 上叫 ' + f.name + '，改用这个名字'); r.d.item = f.name; r.d.ctries = 0; r.next = t + MIN; return;
          }
          if (!r.d.fromPk && !r.d.swapped){ r.d.swapped = 1; r.d.fromPk = 1; r.d.ctries = 0; r.note = '来源在，换原生接口再传'; r.next = t + MIN; return; }
        }
        return park(c, r, why, code, () => { r.d.ctries = 0; });
      }
      return park(c, r, why, 'vps', () => { r.d.ctries = 0; });
    }
    r.note = '传输出错，重试'; r.next = t + 2 * MIN; return;
  }
  r.pct = 1;
  delete r.d.ext;
  if (Number(s.bytes) > 0) await fullClear(c, r.d.dst || await primaryOf(c), '传成功了一部');
  /* 3.3.1：从 PikPak 原生接口下载成功了 = 验证过了：清掉记号（控制台的告警跟着收） */
  if (r.d.fromPk){ c.memo.pkv = null; await kvPut(c.env, 'pk:verify', null).catch(() => {}); }
  go(r, 'verify');
  r.next = now() + LIMIT.verifySettle;          // 两边的目录列表刷新一下再核对
}

const gb = (n) => (Math.max(0, Number(n) || 0) / 1073741824).toFixed(2) + ' GB';
/** 两端核对（用户：「经常触发两端核对不一致，重新传输」）：
    · 列目录失败（传输 Worker 回 502）= 没核对成：抛暂时性错误，过会儿再核对，不补传、不算次数
      （907 的核对把列失败也回成 ok: 0；那种回包里有 src.err / dst.err，一样当没核对成）
    · 第一次不一致：隔 2 分钟再核对一次（刚传完，两边的列表可能还没刷新），还不一致才补传
    · 补传只传缺的 / 大小不对的（rclone copy 跳过已经一样的），第二次起改从 PikPak 原生接口拿
    · Dropbox 那边多出来的不算不一致；补传 3 次还不一致才停下，失败原因写清楚缺了哪些 */
async function stVerify(c, r){
  const t = now();
  await dstLive(c, r);
  await followGroup(c, r);                         // 3.3：同一部剧整组换了目标 → 这一条整个文件夹重传过去（回到 copy）
  if (r.stage !== 'verify') return;
  /* 批量传输的成员（2.6）：prefetch 一次核对了这一批（batch-verify），回包和单个核对一样，下面照旧逐条判断 */
  const m = r.bat > 0 ? c.memo.verify : null;
  if (m && m.later.has(r.id)){ r.next = t + MIN; return; }
  if (m && m.err.has(r.id)) throw m.err.get(r.id);
  const v = (m && m.res.get(r.id)) || await tf(c, 'verify', withDst(r, withSub(r, { item: r.d.item, kind: r.d.kind })));
  const sideErr = (v.src && v.src.err) || (v.dst && v.dst.err);
  if (v.src && v.src.err && acctMoved(c, r) && SRC_NONE.test(v.src.err)) return acctRequeue(c, r);      // 3.4.5
  if (v.src && v.src.err && SRC_NONE.test(v.src.err) && swRecent(c)) return swWait(c, r);      // 3.5.1：传输刚换完、这边的账号还没存
  if (v.src && v.src.err && SRC_NONE.test(v.src.err) && await srcLost(c, r)) return;
  if (sideErr) throw err('核对时列目录失败：' + String(sideErr).slice(0, 100), { net: 1 });
  if (v.ok){
    await clog(c, r.id, '两端核对一致：' + v.src.count + ' 个文件 / ' + gb(v.src.bytes) +
      (v.extra ? '（Dropbox 那边多 ' + v.extra + ' 个，不影响）' : '') + (r.d.vtries ? '，补传 ' + r.d.vtries + ' 次后' : ''));
    delete r.d.vbad; delete r.d.full; delete r.d.left; delete r.d.pkt; delete r.d.burn; delete r.d.burnN;
    /* 3.3：落在备用空间里了（目标不是主目标）：记下，控制台据此提醒合并；合并完成以前同一部剧新来的季也放这儿 */
    const dsts = (await tfCaps(c)).dsts;
    if (r.d.dst && dsts.length && r.d.dst !== dsts[0])
      await (await db(c.env)).prepare('INSERT OR REPLACE INTO tj_spare (rid, dst, at, merged) VALUES (?, ?, ?, 0)').bind(r.id, r.d.dst, now()).run();
    return go(r, 'purge');
  }
  const miss = v.missingCount != null ? v.missingCount : (v.missing || []).length;
  const diff = v.differCount != null ? v.differCount : (v.differ || []).length;
  const what = miss || diff
    ? [miss ? '缺 ' + miss + ' 个' : '', diff ? '大小不对 ' + diff + ' 个' : ''].filter(Boolean).join('、')
    : '文件数 ' + (v.src || {}).count + ' / ' + (v.dst || {}).count + '，大小 ' + gb((v.src || {}).bytes) + ' / ' + gb((v.dst || {}).bytes);
  const sample = (v.missing || []).slice(0, 3).concat((v.differ || []).slice(0, 2).map(x => x.path + '（' + x.src + ' → ' + x.dst + '）'));
  r.d.left = Math.max(0, Number((v.src || {}).bytes || 0) - Number((v.dst || {}).bytes || 0));   // 3.3：还差多少（等空间时按它算）
  /* 3.3：这一条所在的 Dropbox 传满了（批量作业报 insufficient_space）：不在原地补传，整部剧换 / 等它腾出空间 */
  if (r.d.full){
    await clog(c, r.id, '两端核对不一致（' + what + '），这一批传的时候 Dropbox 满了');
    if (r.bat) r.d.rode = r.bat;                     // 传过一半：整组换的时候旧的那份要记着删
    go(r, 'copy', '补传');
    delete r.d.full;
    await spaceFull(c, r, r.d.dst || await primaryOf(c));
    return;
  }
  /* 3.4：这一批是因为 PikPak 流量用完停的：缺的等恢复再补，不算补传次数 */
  if (r.d.pkt){
    delete r.d.vbad;
    await clog(c, r.id, '两端核对不一致（' + what + '），这一批' + (r.d.pkt === 1 ? '传的时候 PikPak 流量用完了：等恢复再补' : '的作业是被停掉的：接着补，不算补传次数'));
    delete r.d.pkt;
    if (r.bat){ r.d.rode = r.bat; r.bat = 0; delete r.d.batch; }
    go(r, 'copy', '补传');
    if (await trafficHold(c, r)) trafficWait(c, r);
    return;
  }
  r.d.vbad = (r.d.vbad || 0) + 1;
  await clog(c, r.id, '两端核对不一致（' + what + '）' + (sample.length ? '：' + sample.join('，') : '') +
    (r.d.vbad === 1 ? '，2 分钟后再核对一次' : ''));
  if (r.d.vbad === 1){
    r.note = '核对不一致（' + what + '），2 分钟后再核对一次';
    r.next = t + LIMIT.verifyRecheck;
    return;
  }
  r.d.vbad = 0;
  r.d.vtries = (r.d.vtries || 0) + 1;
  if (r.d.vtries > LIMIT.recopyMax) return fail(r, '补传 ' + LIMIT.recopyMax + ' 次后两端还是对不上（' + what + '）', 'verify');
  /* 3.1：批量的作业报 404（WebDAV 打不开来源：failed to open source object: Not Found）→ 第一次补传就从 PikPak 原生接口拿，不再先走一遍 WebDAV */
  r.d.fromPk = r.d.vtries >= 2 || !!r.d.b404;
  /* 批量里对不上的（2.6）：离开那一批，走原来一个一个补传的路（那一批的作业已经传完了；别的批在传时排队等） */
  if (r.bat){ await clog(c, r.id, '离开批量 #' + r.bat + '，单个补传'); r.d.rode = r.bat; r.bat = 0; delete r.d.batch; }
  go(r, 'copy', '补传 ' + (miss + diff || '') + (miss + diff ? ' 个文件' : '缺的文件') + (r.d.fromPk ? '（改从 PikPak 原生接口）' : ''));
}

/* ── 追踪码（v2.3）：[auto-m550-r13] / [auto-tv1399s2-r14] ── */
const autoTagOf = (r) => '[auto-' + (r.src === 'tv' ? 'tv' + r.tmdb + 's' + (r.season || 1) : 'm' + r.tmdb) + '-r' + r.id + ']';
const TAG_ANY = /[.\s]*\[?auto-(?:m|tv)\d{1,9}(?:s\d{1,3})?-r\d{1,12}\]?/ig;
/** 名字里加上追踪码：文件加在扩展名前面；名字是空格分隔的用空格，点分隔的用点（旧的追踪码先去掉） */
function withTag(name, tag, kind){
  name = String(name || '').replace(TAG_ANY, '');
  const m = kind === 'file' ? /^(.*?)(\.[A-Za-z0-9]{1,6})$/.exec(name) : null;
  const stem = m ? m[1] : name, ext = m ? m[2] : '';
  const sep = /\s/.test(stem) && !/\./.test(stem) ? ' ' : '.';
  return stem + sep + tag + ext;
}
/** 3.3.10：名字开头那一段没有字母、数字（传输 919 以前「许愿吧，精灵…」改出来是「，.2160p.DV.[Full-13]…」）：
    还在等待凑批的，用请求的中文名补上标题（剧集补上 Sxx），在 PikPak 上改一次名（和加追踪码一样走 PikPak 接口）。只试一次 */
async function fixHeadless(c, r){
  const item = String(r.d.item || ''), head = item.split('.')[0];
  if (r.d.headFix || !item || /[\p{L}\p{N}]/u.test(head) || !(c.cfg.pkUser && c.cfg.pkPass)) return;
  const title = String(r.title || '').replace(/[\\/:*?"<>|]/g, ' ').trim().replace(/\s+/g, '.');
  if (!/[\p{L}\p{N}]/u.test(title)) return;
  r.d.headFix = 1;
  let rest = item.slice(head.length);
  if (r.src === 'tv' && r.season > 0 && !/\.S\d{2}(?=[.\-\[]|$)/i.test(rest)) rest = '.S' + String(r.season).padStart(2, '0') + rest;
  const name = title + rest;
  const home = await homeOf(c, r);
  const hit = await kidFind(c, home, item);
  if (!hit) return;
  try { await pkRename(c, hit.id, name, home); }
  catch (e){
    if (e.net || mustWait(e)){ delete r.d.headFix; throw e; }
    return clog(c, r.id, '名字开头缺了标题，想改成 ' + name + ' 没改成（' + String(e.message).slice(0, 60) + '），照原名传');
  }
  hit.name = name;
  const back = await pkFile(c, String(hit.id), [home]).catch(e => { if (e.budget) throw e; return null; });
  r.d.item = hit.name = String((back && back.name) || name);
  await clog(c, r.id, '名字开头缺了标题（只剩「' + head + '」）：用中文名补上，改成 ' + r.d.item);
}

/** 开始传 Dropbox 之前，在 PikPak 上把这一部改个带追踪码的名字。
    改不成（关了、没填 PikPak、/auto 里找不到、PikPak 拒绝）就照原名传：r.d.tag = ''，不耽误 */
async function tagItem(c, r){
  const tag = autoTagOf(r);
  if (String(r.d.item || '').includes(tag)){ r.d.tag = tag; return; }
  const skip = async (why) => { r.d.tag = ''; await clog(c, r.id, '不加追踪码（' + why + '），照原名传'); };
  if (c.cfg.tagNames === false){ r.d.tag = ''; return; }
  if (!(c.cfg.pkUser && c.cfg.pkPass)) return skip('没填 PikPak 账号');
  /* 剧集区的在 /auto/ram2 里找；这一轮同一个文件夹只列一次（2.6：一批 16 部一起加追踪码） */
  const home = await homeOf(c, r);
  const hit = await kidFind(c, home, r.d.item);
  if (!hit) return skip('/' + (c.env.AUTO_DIR || 'auto') + (r.d.sub ? '/' + r.d.sub : '') + ' 里没找到 ' + r.d.item);
  const name = withTag(r.d.item, tag, r.d.kind);
  try { await pkRename(c, hit.id, name, home); }
  catch (e){ if (e.net || mustWait(e)) throw e; return skip('PikPak：' + e.message); }
  /* 改成了就先记下新名字（2.6：一轮给十几部加追踪码，读回来之前可能就用完了子请求预算；
     下一轮看到名字里已经有追踪码就不再改，不会拿旧名字去找、找不到就照旧名传） */
  r.d.item = name; hit.name = name;
  const back = await pkFile(c, String(hit.id), [home]);
  hit.name = String((back && back.name) || name);            // 这一轮列出来的那一份也跟着改名
  r.d.item = String((back && back.name) || name);
  r.d.tag = r.d.item.includes(tag) ? tag : '';
  await clog(c, r.id, r.d.tag ? '加上追踪码：' + r.d.item : '改了名但追踪码没留住：' + r.d.item);
}

/* ── 文件抵达 /auto 自动通过最终审核（v2.4；v2.2 起「片库收录了才算」，现在抵达就算）── */
const autoOn = (c, r) => c.cfg.autoReady !== false && !!r.d.item;
/** 这一轮要不要先一次问完片库：删完 PikPak 的、等审批的 */
const wantsSync = (c, r) => autoOn(c, r) && ((r.stage === 'purge' && !!r.d.purged) || r.stage === 'release');
function finish(r, note){
  r.stage = 'done'; r.since = now(); r.next = 0; r.pct = 1; r.note = note || STAGE_TEXT.done;
}
/** 片库的回答 → 'has' 收录了 · 'off' 片库不收录 /auto（老版本、关了、口令不对）· 'wait' 还没有 / 没问成。
    按名字认，也按追踪码认（名字写法对不上、已经被挪进 ram / ram2 都算；挪走了顺手记下归宿） */
function libVerdict(r, s){
  if (!s || s.err) return 'wait';
  if (s.locked) return 'wait';                       // 3.5：口令对不上、锁着：会好的，接着催
  if (s.off) return 'off';
  if (s.has && s.has[r.d.item]) return 'has';
  const w = r.d.tag && s.where && s.where[String(r.id)];
  if (w && (r.d.kind !== 'dir' || w.ready)){
    if (!w.auto && !r.d.home) r.d.home = { path: w.path, at: now() };
    return 'has';
  }
  return 'wait';
}
/** 问片库这一部（顺便让它马上重看一眼 /auto）。这一轮已经一次问过的就用那一份；问不成不算出错 */
async function libCheck(c, r){
  const m = c.memo.sync;
  let s = m && (m.off || m.err || (m.has && r.d.item in m.has)) ? m : null;
  if (!s){
    try { s = await streamSync(c, [r.d.item], r.d.kind === 'dir', r.d.tag ? [String(r.id)] : []); }
    catch (e){ if (e.budget) throw e; s = { err: String(e.message || e) }; }
  }
  return { k: libVerdict(r, s), why: s.why || s.err || '' };
}
/** 文件抵达 /auto（两端核对一致、PikPak 那份删了）：自动通过最终审核 → 可以播放。
    片库当场收录了就完事；还没收录（Dropbox 的列表慢几秒、片库连不上）照样通过，之后每分钟催片库一次（libNudge），
    App 上「立即播放」按下去时也会再催一次。片库不收录 /auto（老版本）也通过，日志写清楚要等工作人员挪进片库才能播放 */
async function autoPass(c, r){
  const { k, why } = await libCheck(c, r);
  r.d.ready = now();
  const moved = r.d.home ? '（工作人员已经挪到 ' + r.d.home.path + '）' : '';
  if (k === 'has'){
    r.d.lib = now();
    await clog(c, r.id, '文件已抵达 /auto，自动通过最终审核；片库已收录 → 可以播放了' + moved);
    return finish(r, '可以播放（自动通过最终审核）');
  }
  finish(r, '自动通过最终审核');
  if (k === 'off'){
    r.d.lib = 'off';
    await clog(c, r.id, '文件已抵达 /auto，自动通过最终审核；但片库不收录 /auto（' + why + '），要等工作人员挪进片库才能播放');
    return;
  }
  r.d.libTries = 0;
  r.next = now() + LIMIT.autoPoll;            // done 的这一条留个 next：libNudge 接着催片库
  await clog(c, r.id, '文件已抵达 /auto，自动通过最终审核；片库还没收录' + (why ? '（' + why.slice(0, 80) + '）' : '') + '，每分钟催一次');
}

/** 自动通过以后片库还没收录的（done、next > 0）：一次问完，收录了就停；前 15 次每分钟，之后每 30 分钟，一天还不行就不催了。
    只改 data / next（不动 updated：App 上的时间不跳） */
async function libNudge(env, c){
  if (depOpenUntil(c, 'stream') || c.n >= c.max - 2) return;
  const d = await db(env);
  const list = ((await d.prepare("SELECT * FROM tj_req INDEXED BY tj_req_stnext WHERE stage = 'done' AND next > 0 AND next <= ? ORDER BY next LIMIT 30")
    .bind(now()).all()).results || []).map(rowOf);
  if (!list.length) return;
  let s;
  try {
    s = await streamSync(c, [...new Set(list.map(r => r.d.item).filter(Boolean))].slice(0, 50), list.some(r => r.d.kind === 'dir'),
                         list.filter(r => r.d.tag).map(r => String(r.id)).slice(0, 50));
  } catch (e){ if (e.budget) throw e; s = { err: String(e.message || e) }; }
  const stmts = [];
  for (const r of list){
    const k = libVerdict(r, s);
    if (k === 'has'){
      r.d.lib = now(); r.next = 0;
      await clog(c, r.id, '片库已收录 → 可以播放了' + (r.d.home ? '（在 ' + r.d.home.path + '）' : ''));
    } else if (k === 'off'){
      r.d.lib = 'off'; r.next = 0;
      await clog(c, r.id, '片库不收录 /auto（' + (s.why || '') + '），要等工作人员挪进片库才能播放');
    } else {
      r.d.libTries = (r.d.libTries || 0) + 1;
      const age = now() - (r.d.ready || r.since || 0);      // 3.5：一天以后改成 6 小时催一次，最多 14 天（以前一天就不催了）
      if (age > LIMIT.libDays){ r.next = 0; await clog(c, r.id, '片库 14 天都没收录，不再催'); }
      else r.next = now() + (r.d.libTries < 15 ? LIMIT.autoPoll : age < DAY ? 30 * MIN : 6 * HOUR);
    }
    stmts.push(d.prepare('UPDATE tj_req SET data = ?, next = ?, rev = rev + 1 WHERE id = ? AND rev = ?')
      .bind(JSON.stringify(r.d), r.next || 0, r.id, r.rev));
  }
  await d.batch(stmts);
}

async function stPurge(c, r){
  if (!r.d.purged){
    /* 批量传输的成员（2.6）：prefetch 一次删了 8 个（batch-purge），这几条已经记下删了；删失败的照旧退避重来 */
    const m = r.bat > 0 ? c.memo.purge : null;
    if (m && m.later.has(r.id)){ r.next = now() + MIN; return; }
    if (m && m.err.has(r.id)) throw m.err.get(r.id);
    await tf(c, 'purge', withSub(r, { item: r.d.item, kind: r.d.kind }));
    if (r.d.task && c.cfg.pkUser) await pkDelTasks(c, [r.d.task], false).catch(e => { if (e.budget) throw e; });
    r.d.purged = now();
    await clog(c, r.id, '传输完成，PikPak 那份已删：' + (r.d.dst || 'dropbox:') + autoPath(c, r));
  }
  /* 3.3：整部剧换过目标的：新的这份核对一致了，删掉旧的那个 Dropbox 上传过（一半）的那份（传输只删带追踪码的；已经没了算删了） */
  if (r.d.drops && r.d.drops.length){
    const keep = [];
    for (const rm of r.d.drops){
      if (rm === r.d.dst) continue;
      try { await tf(c, 'drop', withSub(r, { item: r.d.item, kind: r.d.kind, dst: rm })); await clog(c, r.id, rm + ' 上传过的那份删掉了（已经整个传到 ' + (r.d.dst || '主 Dropbox') + '）'); }
      catch (e){
        if (e.budget) throw e;
        if (transientErr(e)) keep.push(rm);
        else await clog(c, r.id, rm + ' 上传过的那份没删成（' + String(e.message).slice(0, 80) + '），留着，要手动删：' + rm + autoPath(c, r));
      }
    }
    if (keep.length){ r.d.drops = keep; r.next = now() + 5 * MIN; return; }
    delete r.d.drops;
  }
  if (autoOn(c, r)) return autoPass(c, r);
  go(r, 'release');
  r.next = now() + LIMIT.releasePoll;
}

async function stRelease(c, r){
  /* 开着「抵达 /auto 自动通过」：等审批的（升级之前进来的、以前片库不收录时停在这儿的）也直接通过 */
  if (autoOn(c, r)) return autoPass(c, r);
  await dstLive(c, r);
  /* 剧集区的（2.6）在 dropbox:auto/ram2 里看：一次问完时放在 tv 里 */
  const g = c.memo.existsBy && c.memo.existsBy.get(r.d.dst || '');
  const batch = g && (r.d.sub ? g.tv : g.exists);
  const exists = batch && r.d.item in batch ? batch[r.d.item] : (await tf(c, 'exists', withDst(r, withSub(r, { item: r.d.item })))).exists;
  if (!exists){
    await clog(c, r.id, '已发行（不在 Dropbox 的 /auto 里了）');
    return finish(r);
  }
  r.next = now() + LIMIT.releasePoll;
}

const STAGES = { queued: stQueued, download: stDownload, clean: stClean, check: stCheck, rename: stRename, ready: stReady,
                 copy: stCopy, verify: stVerify, purge: stPurge, release: stRelease };
/** 需要 PikPak 账号的步骤 */
const NEEDS_PK = new Set(['download', 'clean']);

/** 3.4.1：这一部是用别的 PikPak 账号推的（换过账号了）：文件在旧账号上，这边和 VPS 都看不到。
    忘掉文件，同一个规格重新推，不算试过。批量作业里的等那一批完了再说；核对的先核对（可能早传完了），来源没了才重推 */
const SRC_NONE = /not found|没有这个文件|没有这一项|不在了/i;
const ACCT_STAGES = new Set(['download', 'clean', 'check', 'rename', 'ready', 'copy', 'verify']);
const acctMoved = (c, r) => !!(r.d.acct && c.cfg.pkUser && ACCT_STAGES.has(r.stage) && r.d.acct !== acctOf(c.cfg));
/** 重推也分批（3.4.3）：在重推的 + 新账号上在下载的不超过 PikPak 同时云下载的位子。回前面还有几部，-1 = 轮到了 */
async function acctAhead(c, r){
  if (!c.memo.rq){
    const rows = ((await (await db(c.env)).prepare(`SELECT * FROM tj_req WHERE stage IN ('queued', 'download', 'clean', 'check', 'rename', 'ready', 'copy')`).all()).results || []).map(rowOf);
    const busy = rows.filter(x => x.stage === 'queued' ? x.d.again : x.stage === 'download' && !acctMoved(c, x)).length;
    c.memo.rq = { ids: relSort(rows.filter(x => acctMoved(c, x) && !x.d.batch)).map(x => x.id), room: Math.max(0, (c.cfg.pkSlots || CFG_DEF.pkSlots) - busy) };
  }
  const i = c.memo.rq.ids.indexOf(r.id);
  return i < c.memo.rq.room ? -1 : i;
}
async function acctRequeue(c, r){
  if (r.d.job) await stopJob(c, r.d.job);
  await clog(c, r.id, '换了 PikPak 账号，这一部的文件在旧账号上：同一个规格重新推（不算试过）');
  repush(r, '换了 PikPak 账号，重新推');
}
/** 忘掉 PikPak 上的文件，同一个规格回到排队，不算试过（换了账号、来源没了） */
function repush(r, note){
  const tid = r.d.cur && r.d.cur.tid;
  if (r.d.cstart || r.d.rode || r.d.vtries || r.bat || r.stage === 'verify') r.d.redo = 1;      // Dropbox 上可能已经有一部分：再传的时候按大小认
  const { burn, burnN } = r.d;
  forget(r);
  if (burn){ r.d.burn = burn; if (burnN) r.d.burnN = burnN; }
  for (const k of ['cstart', 'cbAt', 'spaceWait', 'left', 'full', 'pushTry', 'miss', 'mm']) delete r.d[k];
  if (tid != null) r.d.again = tid;
  r.d.errs = 0; delete r.d.errSince;
  r.stage = 'queued'; r.pct = 0; r.since = r.next = now(); r.note = note;
}
/** 核对时说来源不在了：问 PikPak 是不是真没了，是就重推（Dropbox 上已经传好的按大小认，不重读）。回 true = 处理了 */
async function srcLost(c, r){
  if (!canHeal(c, r)) return false;
  const f = await pkFile(c, r.d.file, async () => [await homeOf(c, r)]);
  if (f && !f.trashed) return false;
  await lostSrc(c, r, '核对的时候来源不见了');
  return true;
}
/** 3.5 来源没了（/auto 被删、被谁清掉了）：不是规格的错，同一个规格最多重推 goneMax 次，再没了才换规格 */
async function lostSrc(c, r, why){
  if ((r.d.gone || 0) >= LIMIT.goneMax || !(r.d.cur && r.d.cur.tid != null)) return drop(c, r, why);
  r.d.gone = (r.d.gone || 0) + 1;
  await clog(c, r.id, why + '：同一个规格重新推（第 ' + r.d.gone + ' / ' + LIMIT.goneMax + ' 次）');
  repush(r, '文件不见了，重新推');
}

/** 3.5 机密 / 账号 / 远端配得不对（要人改设置）：不是这一部的错。回一句「要人做什么」；不是这种 = '' */
function needFix(e){
  if (!e) return '';
  const m = String(e.message || ''), no = e.status === 401 || e.status === 403;
  if (/didn't find section in config file|没有这个远端/i.test(m)) return 'VPS 上 rclone 没有这个远端：在传输设置里把远端名字改对';
  if (e.lb && no) return '影片库的口令对不上：把影片库 Worker 的 GATE 填进请求添加的 LB_GATE';
  if (e.tf && no) return '传输的口令对不上：把传输 Worker 的 LINK_KEY 填进请求添加的 LINK_KEY';
  if (e.conf) return '设置没填全：' + m.slice(0, 80);
  if (e.auth || e.pk && no) return 'PikPak 登录不上：在请求添加的控制面板重新填账号密码，或者用这个账号在 App 里登录一次过验证';
  return '';
}
/** 等着人改设置：10 → 20 → 30 分钟看一次，改好了自己接着；不算出错次数 */
function keyWait(c, r, fix){
  const n = r.d.keyN = (r.d.wait === 'key' ? r.d.keyN || 0 : 0) + 1;
  if (n === 1) clog(c, r.id, fix + '（等着，改好了自己接着）');
  r.d.wait = 'key'; r.d.fix = fix; r.note = fix + '。改好了自己接着';
  r.d.errs = 0; delete r.d.errSince;
  r.next = now() + Math.min(30, 10 * n) * MIN;
}
/** 同一步待太久（14 天；等流量的 35 天）：放弃这一次，原因码按在等什么算，外面好了照 REV 自己重来 */
const GIVE_AS = { space: 'dropbox_full', pkspace: 'pk_full', key: 'auth', auth: 'auth', pkverify: 'auth', pktraffic: 'pk_traffic', pkslow: 'pk_traffic', release: 'pk_traffic' };
async function tooLong(c, r){
  if (r.stage === 'release' || r.d.batch || !(r.since > 1e12)) return false;
  const code = GIVE_AS[r.d.wait] || '', max = code === 'pk_traffic' ? LIMIT.trafficMax : LIMIT.stageMax;
  if (now() - r.since < max) return false;
  if (r.d.job) await stopJob(c, r.d.job);
  const why = '「' + STAGE_TEXT[r.stage] + '」待了 ' + Math.round(max / DAY) + ' 天：' + String(r.note || '').slice(0, 120);
  await clog(c, r.id, why + '，这一次先放弃');
  fail(r, why, code || (r.d.wait === 'hold' ? failCode(r.note, r.stage) : 'stall'));
  return true;
}
async function advance(c, r){
  const fn = STAGES[r.stage];
  if (!fn) return;
  const before = r.stage;
  if (await tooLong(c, r)) return;
  /* 要用的依赖在熔断：原地等它恢复（错开一点，免得恢复那一刻一窝蜂） */
  for (const dep of STAGE_DEPS[r.stage] || []){
    const until = depOpenUntil(c, dep);
    if (until){ r.note = DEPS[dep] + '暂时不可用，等它恢复'; r.next = until + Math.floor(Math.random() * 20000); return; }
  }
  if (NEEDS_PK.has(r.stage) && !(c.cfg.pkUser && c.cfg.pkPass)){
    keyWait(c, r, '还没填 PikPak 账号：在请求添加的控制面板填上'); r.next = now() + 5 * MIN; return;
  }
  /* 3.0：整理 / 改名时原地等 pikpak: 远端（healMissing 记的 hold）：这一次重新看，还找不到它再记上 */
  if (r.d.wait === 'hold' && r.stage !== 'queued') delete r.d.wait;
  if (['pktraffic', 'pkslow', 'pkspace', 'switch'].includes(r.d.wait)) delete r.d.wait;      // 3.4：重新看，还等着的再记上
  if (acctMoved(c, r) && !r.d.batch && r.stage !== 'verify'){
    const n = await acctAhead(c, r);
    if (n < 0) return acctRequeue(c, r);
    r.d.wait = 'release'; r.note = '换了 PikPak 账号，这一部要重新推，排着：前面还有 ' + n + ' 部'; r.next = now() + 5 * MIN;
    return;
  }
  try {
    await fn(c, r);
    if (r.stage === before && r.d.errs){ r.d.errs = 0; delete r.d.errSince; }
    if (r.d.wait === 'key') delete r.d.wait;
    if (r.d.wait !== 'key'){ delete r.d.keyN; delete r.d.fix; }
  } catch (e){
    if (e.budget){ r.next = now(); return; }
    /* 3.5.1：在换号：等一分钟；刚才作业没了算的那一次也还回去 */
    if (e.switching){ if (r.d.wait !== 'switch' && r.d.lost > 0) r.d.lost--; r.d.cutN = 0; return swWait(c, r); }
    if (swRecent(c) && !acctMoved(c, r) && e.tf && (srcGone(e.message) || SRC_NONE.test(e.message || '')) && !(e.body && e.body.side === 'dst')) return swWait(c, r);
    /* 3.4：PikPak 本月下载流量用完：等它恢复，不算出错（以前攒的次数也清掉：都是它） */
    if (e.traffic){ r.d.errs = 0; delete r.d.errSince; return trafficWait(c, r); }
    /* 3.4.1：换过 PikPak 账号、核对时来源不在了（旧账号上的） */
    if (r.stage === 'verify' && acctMoved(c, r) && SRC_NONE.test(e.message || '') && !(e.body && e.body.side === 'dst')) return acctRequeue(c, r);
    if (e.circuit){ r.note = String(e.message); r.next = (e.until || now() + 2 * MIN) + Math.floor(Math.random() * 20000); return; }
    /* 影片库 409（源闸门忙，2.8）：不是出错，照 Retry-After 再来（最多 2 分钟），不算出错次数、不算熔断 */
    if (e.busy){
      const w = clamp(Number(e.wait) || 5000, 5000, LIMIT.lbBusyMax);
      r.note = '影片库忙（' + String(e.message).replace(/^影片库：/, '').slice(0, 80) + '），' + Math.round(w / 1000) + ' 秒后再来';
      r.next = now() + w;
      /* 影片库的闸门按源排队：这一轮后面同一个源排队的也照这个等，不再去排一次闸门（排 20 秒再回 409，白花子请求和这一轮的时间） */
      if (r.stage === 'queued') (c.memo.lbBusy || (c.memo.lbBusy = {}))[r.src] = r.next;
      return;
    }
    /* 影片库 503 + pk（2.8 复查）：列 / 建 /auto、剧集区的文件夹时碰上它那边的 PikPak 登录不上。熔断不算它了（depResult），
       所以这里和推送碰上的一样：原地等 10 分钟、不算出错次数，这一轮后面排队的也不再去问（c.memo.lbHold）——
       不然每一条都去列一次、每一条都记一次出错 */
    if (e.acct) return pushHold(c, r, lbHoldWhy(e));
    if (r.stage === 'verify' && SRC_NONE.test(e.message || '') && e.body && e.body.side === 'src' && await srcLost(c, r)) return;
    const fix = needFix(e);
    if (fix) return keyWait(c, r, fix);              // 3.5：以前 20 次就判失败
    if (e.bug){ await clog(c, r.id, '内部状态出错：' + e.message); return fail(r, '内部状态出错：' + e.message, 'internal'); }
    const transient = transientErr(e) || !!e.cool;
    r.d.errs = (r.d.errs || 0) + 1;
    r.d.errSince = r.d.errSince || now();
    r.note = String(e.message || e).slice(0, 160);
    await clog(c, r.id, STAGE_TEXT[r.stage] + ' 出错（第 ' + r.d.errs + ' 次）：' + r.note);
    /* 3.5：文件已经到 Dropbox 了，只是 PikPak 那份清不掉：照常上架，不判失败；等发行的一直问 */
    const stuck = !transient && r.d.errs >= LIMIT.stepErrors || transient && now() - r.d.errSince > LIMIT.depGiveUp;
    if (stuck && r.stage === 'purge' && !r.d.purged){
      r.d.purged = now(); r.d.errs = 0; delete r.d.errSince; delete r.d.drops; r.next = now();
      return clog(c, r.id, 'PikPak 那份一直清不掉（' + r.note + '）：文件已经到了，照常上架，那一份留着');
    }
    if (r.stage === 'release'){ r.next = now() + 30 * MIN; return; }
    if (!transient && r.d.errs >= LIMIT.stepErrors) return fail(r, STAGE_TEXT[r.stage] + '一直出错：' + r.note);
    if (transient && now() - r.d.errSince > LIMIT.depGiveUp) return fail(r, STAGE_TEXT[r.stage] + '：依赖一天都连不上，停下等人处理（' + r.note + '）');
    /* 退避：2、4、8…30 分钟（暂时性的减半），带 ±15% 抖动 */
    const mins = Math.min(30, 2 ** Math.min(r.d.errs, 5)) / (transient ? 2 : 1);
    r.next = now() + Math.round(mins * MIN * (0.85 + Math.random() * 0.3));
  }
}

/* ══════════════════════════════════════════════════════════════════
   智能队列
   · 先把开了头的做完：发行检查 / 删 PikPak / 核对 > 传输 > 改名 / 清洗 > 云下载 > 排队中的
     （越往后的一步越早腾出 PikPak 和 VPS 的位子，整条流水线就不会堵在中间）
   · 排队中的按「这个人的第几个」打散：每个人的第一个先上，一个人连点五部不会把别人挤到后面
   · 同一档里人多的（好几个人在等）优先，再按到期时间、先来后到
   · 资源位：PikPak 同时云下载、VPS 同时传输各有上限（面板里调），满了排队等，不算出错
   · 批量：这一轮要问的 rclone 作业一次问完（/api/link/jobs），要看的发行检查列一次目录（/api/link/exists）
   ══════════════════════════════════════════════════════════════════ */
const STAGE_PRI = { purge: 9, verify: 8, release: 7, copy: 6, ready: 5, rename: 5, check: 4, clean: 4, download: 3, queued: 1 };
function schedule(rows){
  const list = rows.map(rowOf);
  const seen = new Map();
  for (const r of list.filter(r => r.stage === 'queued').sort((a, b) => (a.created || 0) - (b.created || 0))){
    const u = r.users[0] || '';
    const k = seen.get(u) || 0;
    r._fair = k; seen.set(u, k + 1);
  }
  /* 最后按编号（2.6）：请求中心一次提交的 created 都一样，以前靠 D1 按 next 索引回来的顺序（同一时刻的按编号），
     加了 stage 索引以后 D1 可能换一个索引、回来的顺序跟着变；写明白，不看 D1 挑哪个索引 */
  return list.sort((a, b) => (STAGE_PRI[b.stage] || 0) - (STAGE_PRI[a.stage] || 0)
    || (a._fair || 0) - (b._fair || 0)
    || b.users.length - a.users.length
    || (a.next || 0) - (b.next || 0)
    || (a.created || 0) - (b.created || 0)
    || a.id - b.id);
}
async function loadSlots(c){
  const rows = (await (await db(c.env)).prepare("SELECT stage, data FROM tj_req WHERE stage IN ('download', 'copy')").all()).results || [];
  let pk = 0, vps = 0, cost = 0, native = 0, pkBytes = 0;
  for (const x of rows){
    if (x.stage === 'download'){ pk++; try { pkBytes += estBytes({ d: JSON.parse(x.data || '{}') || {} }); } catch {} continue; }
    try { const dd = JSON.parse(x.data || '{}') || {}; if (dd.job){ vps++; cost += costOf({ d: dd }); if (dd.fromPk) native++; } } catch {}
  }
  /* batch = 正在传的那一批（2.6，batchStep 填）：它一个作业占着 VPS。vpsCost（3.1）= 在跑的单个传输一共占几路（共用并行预算） */
  c.slots = { pk: { used: pk, max: c.cfg.pkSlots || CFG_DEF.pkSlots }, vps: { used: vps, max: c.cfg.vpsSlots || CFG_DEF.vpsSlots }, batch: 0, vpsCost: cost, native, pkBytes };
  return c.slots;
}
/** 这一轮要问的东西先一次问完：批量的核对和删除（2.6）、rclone 作业（传输 / 改名）、发行检查、片库收录、新请求查重。
    老版本传输 Worker 没有批量接口就退回一个一个问。删 PikPak 放在问片库之前：这一轮刚删完的也一起问（不然 16 条各问一次） */
async function prefetch(c, list){
  if (!depOpenUntil(c, 'vps')){
    await prefetchVerify(c, list);
    await prefetchPurge(c, list);
    const ids = [...new Set(list.filter(r => (r.stage === 'copy' || r.stage === 'rename') && r.d.job).map(r => r.d.job))];
    if (ids.length > 1){
      try { c.memo.jobs = (await tf(c, 'jobs', { ids: ids.slice(0, 12) })).jobs || null; }
      catch (e){ if (e.budget) throw e; }
    }
    /* 发行检查：电影在 dropbox:auto，剧集区的（2.6）放在 tv 里，传输 Worker 910 一起列 dropbox:auto/ram2 */
    const rel = list.filter(r => r.stage === 'release' && r.d.item);
    if (rel.length > 1){
      /* 3.2：按 Dropbox 目标（dst）分组问，一组一次；3.2 以前的（没有 dst）= 主目标，不带 dst（老版本传输照旧） */
      const groups = new Map();
      for (const r of rel){ const k = r.d.dst || ''; if (!groups.has(k)) groups.set(k, []); groups.get(k).push(r); }
      c.memo.existsBy = new Map();
      for (const [dst, rs] of [...groups].slice(0, 3)){
        if (rs.length < 2 && groups.size > 1) continue;            // 一条的照旧单个问
        const items = [...new Set(rs.filter(r => !r.d.sub).map(r => r.d.item))].slice(0, 200);
        const tv = [...new Set(rs.filter(r => r.d.sub).map(r => r.d.item))].slice(0, 200);
        try {
          const j = await tf(c, 'exists', { items, ...(tv.length ? { tv } : {}), ...(dst ? { dst } : {}) });
          c.memo.existsBy.set(dst, { exists: j.exists || null, tv: tv.length ? (j.tv || null) : null });
        } catch (e){ if (e.budget) throw e; }
      }
    }
  }
  /* 等片库收录的：一次问完（老版本片库回 off，这几条以后都不再问） */
  const want = list.filter(r => wantsSync(c, r));
  if (want.length > 1 && !depOpenUntil(c, 'stream')){
    try { c.memo.sync = await streamSync(c, [...new Set(want.map(r => r.d.item))].slice(0, 50), want.some(r => r.d.kind === 'dir'),
                                         want.filter(r => r.d.tag).map(r => String(r.id)).slice(0, 50)); }
    catch (e){ if (e.budget) throw e; c.memo.sync = { err: String(e.message || e) }; }
  }
  /* 新请求先核对片库（v2.5）：请求中心一次提交了好几条的，一次问完 */
  const fresh = list.filter(r => r.stage === 'queued' && r.d.dup === undefined);
  if (fresh.length > 1 && c.cfg.tagNames !== false && !depOpenUntil(c, 'stream')){
    const keys = [...new Set(fresh.map(tmdbKey))].slice(0, 50);
    let s;
    try { s = await streamSync(c, [], false, [], keys); }
    catch (e){ if (e.budget) throw e; s = { err: String(e.message || e) }; }
    c.memo.found = { keys: new Set(keys), s };
  }
}
/** 批量的成员到了核对（2.6）：一批一次 batch-verify（一轮最多问两批），回包按 sub/名字 分给每一条；
    VPS 抖了 = 这几条都没核对成（照旧当暂时性错误）；老版本没有这个接口 = 退回一个一个核对 */
async function prefetchVerify(c, list){
  const groups = new Map();
  for (const r of list) if (r.stage === 'verify' && r.bat > 0 && r.d.item){
    const k = r.bat + '|' + (r.d.dst || '');          // 3.2.1：按批次 + 目标分组（一次 batch-verify 只能看一个 Dropbox）
    if (!groups.has(k)) groups.set(k, []);
    groups.get(k).push(r);
  }
  if (!groups.size) return;
  const m = c.memo.verify = { res: new Map(), err: new Map(), later: new Set() };
  let calls = 0;
  for (const rows of groups.values()){
    for (let i = 0; i < rows.length; i += LIMIT.batchMax){
      const part = rows.slice(i, i + LIMIT.batchMax);
      if (calls >= 2){ for (const r of part) m.later.add(r.id); continue; }
      calls++;
      try {
        const dst = part[0].d.dst || '';                 // 3.2：一组一个目标
        const j = await tf(c, 'batch-verify', { items: part.map(bItem), ...(dst ? { dst } : {}) });
        for (const r of part){ const v = j.results && j.results[bKey(r)]; if (v) m.res.set(r.id, v); }
      } catch (e){
        if (e.budget) throw e;
        if (e.circuit || transientErr(e)) for (const r of part) m.err.set(r.id, err('核对时列目录失败：' + String(e.message).slice(0, 100), { net: 1 }));
      }
    }
  }
}
/** 批量的成员到了删 PikPak（2.6）：8 个一次 batch-purge（一轮最多两次），删掉的云下载任务一次删完；
    这几条记下已删，后面的自动通过 / 问片库照旧（问片库也是一次问完） */
async function prefetchPurge(c, list){
  const rows = list.filter(r => r.stage === 'purge' && r.bat > 0 && !r.d.purged && r.d.item);
  if (!rows.length) return;
  const m = c.memo.purge = { err: new Map(), later: new Set() };
  const tasks = [];
  for (let i = 0; i < rows.length; i += 8){
    const part = rows.slice(i, i + 8);
    if (i >= 16){ for (const r of part) m.later.add(r.id); continue; }
    let j;
    try { j = await tf(c, 'batch-purge', { items: part.map(bItem) }); }
    catch (e){
      if (e.budget) throw e;
      if (e.circuit || transientErr(e)) for (const r of part) m.err.set(r.id, e);
      continue;                                       // 别的错（老版本没有这个接口）：这几条退回一个一个删
    }
    for (const r of part){
      const x = j.results && j.results[bKey(r)];
      if (!x) continue;
      if (x.error){ m.err.set(r.id, err('删 PikPak 那份失败：' + String(x.error).slice(0, 120))); continue; }
      r.d.purged = now();
      if (r.d.task) tasks.push(r.d.task);
      await clog(c, r.id, '传输完成，PikPak 那份已删' + (x.gone ? '（已经不在了）' : '') + '：dropbox:' + autoPath(c, r));
    }
  }
  if (tasks.length && c.cfg.pkUser) await pkDelTasks(c, tasks, false).catch(e => { if (e.budget) throw e; });
}
/** App 看得到的那几项（2.7）：阶段、第几步、百分比、片名、年份、海报、在哪一批。只有这些变了才动 updated——
    App 的 /app/requests 按正文算 ETag（updated 也在里面），以前每存一次都改成现在，等着的那几条（下载中每 1–3 分钟、
    排队等位子每 2 分钟、等凑批每 10 分钟、批量成员每 15 分钟）一存 ETag 就变，App 拿不到 304 */
function appSig(r){
  const v = view(r);
  return [v.stage, v.step, v.pct, v.title, v.year, v.poster, v.batch || 0].join('\u0001');
}
/** 不写 users（2.7）：一轮里从不改 users，写的话会拿这一轮开头读到的旧名单把中途跟上的人盖掉——以前靠跟上时 rev + 1 挡住，
    代价是这一轮推进完的那条（已经挪了文件、开了传输）存不进去，下一轮重做一遍。
    updated：r.touch === false（这一轮推进了、App 看到的没变）就留着库里的（CASE 用的是库里那一行，中途跟上改的也不会被盖回去） */
function saveStmt(d, r){
  return d.prepare(
    `UPDATE tj_req SET title = ?, year = ?, poster = ?, stage = ?, pct = ?, note = ?, data = ?, updated = CASE WHEN ? THEN ? ELSE updated END,
       since = ?, next = ?, bat = ?, rev = rev + 1 WHERE id = ? AND rev = ?`)
    .bind(r.title || '', r.year || '', r.poster || '', r.stage, +r.pct || 0, r.note || '',
          JSON.stringify(r.d || {}), r.touch === false ? 0 : 1, now(), r.since || now(), r.next || 0, r.bat || 0, r.id, r.rev);
}
/** 攒着的请求更新和日志一次写进 D1（一个事务）。rev 对不上的那条（面板刚改过）不写，面板赢。
    写失败（2.7）：放回缓冲里再往上抛，一轮收尾的那次 flush 再写一遍（D1 的 batch 是一个事务：失败 = 一条都没写进去；
    其实写进去了、只是回答丢了的，rev 已经变了，再写一遍什么都不改）。以前先清空缓冲，那一批写失败，这几条已经开的作业、
    挪过的文件就丢了，下一轮再做一遍 */
async function flush(c){
  if (!(c.pending && c.pending.length) && !(c.logs && c.logs.length)) return [];
  const d = await db(c.env);
  const rs = c.pending || [], logs = c.logs || [];
  c.pending = []; c.logs = [];
  const stmts = rs.map(r => saveStmt(d, r))
    .concat(logs.map(([rid, at, msg]) => d.prepare('INSERT INTO tj_log (rid, at, msg) VALUES (?, ?, ?)').bind(rid, at, msg)));
  let res;
  try { res = await d.batch(stmts); }
  catch (e){ c.pending = rs.concat(c.pending || []); c.logs = logs.concat(c.logs || []); throw e; }
  return rs.map((r, i) => { const ok = !!(res[i] && res[i].meta && res[i].meta.changes); if (ok) r.rev++; return { id: r.id, ok }; });
}

/* ══════════════════════════════════════════════════════════════════
   批量传输（2.6）：清洗好的凑够一批（默认 16 部），一个 rclone 作业一起传（16 路并行传输、16 路并发核对）
   · 一批一行 tj_batch：items = 成员，data = 作业号、字节数、看门狗。stage：copy（作业在跑）→ verify → purge → done
   · 一次只跑一批：作业在跑的时候不开下一批，单个传输（补传、老路）一律排队（rclone 的内存）；
     单个传输还在跑也不开批，等它们传完
   · 作业的 key = 批次编号：开作业时 VPS 抖了、这边超时了，下一轮同一个 key 再开，传输 Worker 认出正在跑的那个（reused）
   · 成员停在 copy，不带自己的作业号、不用每轮都排上（next 往后放）；每轮问一次作业进度，成员的百分比一条 SQL 一起改
   · 看门狗在批次上：一小时没有新字节停掉重开（rclone 跳过传完的），作业丢了从断点重开；开不了批量（老版本、
     rclone 不认筛选规则 409 nofilter）→ 这一批的成员退回一个一个传
   · 传完（成功或者出错都一样）：成员一起去核对，一条一条判断，对不上的单个补传，一致的一起删 PikPak
   ══════════════════════════════════════════════════════════════════ */
function batchOf(x){
  let items = [], d = {};
  try { items = JSON.parse(x.items || '[]') || []; } catch {}
  try { d = JSON.parse(x.data || '{}') || {}; } catch {}
  return { ...x, items, d };
}
async function saveBatch(c, b){
  b.updated = now();
  await (await db(c.env)).prepare('UPDATE tj_batch SET stage = ?, items = ?, data = ?, updated = ?, ended = ?, rev = rev + 1 WHERE id = ?')
    .bind(b.stage, JSON.stringify(b.items || []), JSON.stringify(b.d || {}), b.updated, b.ended || 0, b.id).run();
}
/** 作业进度里给面板 / App 看的那几项（910 的 job {detail:1}；老字段没有就是 0） */
const liveOf = (s) => ({ bytes: Number(s.bytes) || 0, total: Number(s.total) || 0, speed: Number(s.speed) || 0,
  eta: s.eta == null ? null : Math.max(0, Math.round(Number(s.eta) || 0)), done: Number(s.transfers) || 0, files: Number(s.totalTransfers) || 0,
  errors: Number(s.errors) || 0 });
/** 这一批传了多少：分母用开批时试列出来的总字节（rclone 的 totalBytes 一边核对一边涨，进度条会往回跳） */
function batchPct(b, live){
  const l = live || b.d.live || {};
  const total = b.d.total || l.total || 0;
  return total ? clamp((l.bytes || 0) / total, 0, 0.99) : 0;
}
/** 给成员、App、面板看的进度只往前走（2.7）：重开以后（看门狗停掉、作业丢了）rclone 新的一组从 0 算起、只算还缺的，
    按上面那样算会从 60% 跳回 5%。记下到过的最大值（b.d.pmax，batchStep 每轮更新），新的一组追上来之前进度条停着；
    字节数跟着折算（App 按 bytes / total 和速度往前推算进度条） */
function batchShown(b, live){
  const l = live || b.d.live || {};
  const total = b.d.total || l.total || 0;
  const pct = Math.max(b.d.pmax || 0, batchPct(b, l));
  return { pct, bytes: Math.max(l.bytes || 0, Math.round(pct * total)), total };
}
const gateNeed = (cfg) => clamp(cfg.batchMin || CFG_DEF.batchMin, 1, clamp(cfg.batchMax || CFG_DEF.batchMax, 1, LIMIT.batchMax));
/** 最早的一部最多等多久：请求中心提交的按面板设的（默认 30 分钟），老版本 App 一部一部提交的（bid = 0）最多 10 分钟 */
const waitOf = (cfg, bid) => { const w = (cfg.batchWait || CFG_DEF.batchWait) * MIN; return bid > 0 ? w : Math.min(w, LIMIT.oldWait); };

/* ── 2.9 智能凑批 ──
   有效的凑批数 need = clamp(等着的 + 预计赶得上的 + 预计新来的, 1, batchMin)：所有人加起来凑不满一批时，不再等永远不会来的那几部。
   硬上限（最早的一部等满 batchWait / 老版本 10 分钟）和 2.6 的退路照旧，所以只会比 2.8 早开（只有 1 部时最多晚 3 分钟，见 gateSmart） */
const smartOn = (cfg) => cfg.batch !== false && cfg.smart !== false;
/** 前面的每一步离「清洗好、加好追踪码」还要多久（预计）：定时任务一分钟一轮，每一步至少一轮。
    ready = 刚进来还没加追踪码的（下一轮就加）；clean = 电影挪一下（一轮）+ 加追踪码；rename = rclone 改名作业（一般几秒）+ 加追踪码；
    check = 整理、核对整季、改名、加追踪码 */
const PREP = { ready: MIN, clean: 2 * MIN, rename: 2 * MIN, check: 5 * MIN };
/** 云下载完了以后还要多久：电影清洗（clean 那一串），剧集整理、核对整季、改名（check 那一串） */
const PREP_DL = { movie: 2 * MIN, tv: 6 * MIN };
const prepDl = (x) => x.src === 'tv' ? PREP_DL.tv : PREP_DL.movie;
/** 前面这一部（不是排队中的，那个见 gateEtas）预计什么时候清洗好、加好追踪码（毫秒时刻）。
    null = 不知道多快（开始下载不到 dlQuiet、还是 0%）：照 2.8 当它赶得上（最多等到最晚开批）；
    Infinity = 一时半会儿清洗不好：云下载停住了 —— 最后一次有进度（pat；还是 0% 的从开始下载算）到现在（没轮上看的到 next）超过 dlQuiet（10 分钟）。
    云下载有进度的：速度量到最后一次有进度为止，再扣掉那以后过去的时间（那几分钟没看过），
      剩下的 =（pat − 开始下载）×（1 − p）÷ p −（现在 − pat），p = stDownload 记下的最大进度（pmax），再加清洗的那几轮。
    2.9 复查（审查结论两条，都是「等的是永远不会来的那几部」）：
    · 以前按（现在 − 开始下载）÷ p 推：进度 50% 以下 3 分钟才看一次，没看的那几分钟也被乘上（1 − p）÷ p（10% 时 9 倍）——
      开始 1 分钟就到 10%（照这个速度还要 9 分钟）的被算成 38 分钟、当成赶不上，先开了一批小的，它们要等这一批传完；
      反过来停在 99% 的，停一分钟只往后推 0.01 分钟，卡了 35 分钟还算「3 分钟后好」。停住的另外判（dlQuiet），速度不再把停住的时间揉进去
    · 以前 0% 的一律「不知道多快、赶得上」：死种推了几个小时（dlStall 2 小时才换规格，换了又从 0% 开始）还是 0%，
      谁的一个死种都让每一批等满 30 分钟（老版本 10 分钟）。现在开始下载 10 分钟还是 0% = 停住了。
    在退避里的（next 还没到）从 next 算起 */
function gateEta(x, t){
  const at = Math.max(Number(x.next) || 0, t);
  if (PREP[x.stage]) return at + PREP[x.stage];
  if (x.stage !== 'download') return null;
  const p = Number(x.p) || 0, since = Number(x.since) || 0, pat = Number(x.pa) || 0;
  if (!since) return null;
  /* 最后一次有进度：0% 的从开始下载算；有进度、没记 pat 的（不该有）不判停住，照 2.9 的老算法。
     停住要「看过了、还是没进度」：一轮推进不过来（一轮 24 条、跑过 22 秒、预算不够）、过了 next 还没轮上看的，只算到 next 为止 ——
     没看过的那几分钟不算停住（看一次就知道了，这一轮末尾那一次凑批照样会看） */
  const last = p > 0 ? (pat >= since ? pat : 0) : since;
  const nx = Number(x.next) || 0, seen = nx > 0 ? Math.min(t, nx) : t;
  if (last && seen - last > LIMIT.dlQuiet) return Infinity;
  if (!(p > 0)) return null;
  const left = p >= 1 ? 0 : last ? Math.max(last - since, MIN) * (1 - p) / p - (t - last) : Math.max(t - since, MIN) * (1 - p) / p;
  return Math.max(t + clamp(left, 0, 7 * DAY), at) + prepDl(x);
}
/** 前面每一部的预计（和 pend 一一对应，同 gateEta：null 不知道、Infinity 一时半会儿清洗不好）。排队中的（2.9 复查）：
    · 推送卡在影片库 / PikPak / 论坛账号的问题上（r.d.wait = 'hold'，pushHold 10 分钟一等）→ Infinity
    · 别的都要先推出去：推的时候 PikPak 有空位（空着的先给，排队中的按 next 先后）就从现在（在退避里的从 next）起，
      没有就等正在下载的一部一部下完（预计下完 = 它的预计 − 清洗那几轮），再加 arriveLead（从提交到清洗好最少要的，和「预计新来的」一样）；
      轮不到（正在下载的都下不完、不知道多快）→ Infinity
    原因 = 以前排队中的一律「不知道多快、赶得上」：PikPak 的位子被几个小时的慢种占着、影片库 / 论坛账号坏了、
    离最晚开批只剩 5 分钟才提交的，都让凑批等满 30 分钟。c.slots 是这一轮的资源位（loadSlots，推进的时候跟着改） */
function gateEtas(c, pend, t){
  const out = pend.map(x => x.stage === 'queued' ? null : gateEta(x, t));
  const frees = [];
  pend.forEach((x, i) => { if (x.stage === 'download' && out[i] != null && out[i] < Infinity) frees.push(out[i] - prepDl(x)); });
  frees.sort((a, b) => a - b);
  const s = c.slots && c.slots.pk;
  let free = s ? Math.max(0, s.max - s.used) : Infinity, k = 0;
  const qs = pend.map((x, i) => i).filter(i => pend[i].stage === 'queued').sort((a, b) => (Number(pend[a].next) || 0) - (Number(pend[b].next) || 0));
  for (const i of qs){
    const x = pend[i], from = Math.max(Number(x.next) || 0, t);
    if (x.w === 'hold') out[i] = Infinity;
    else if (free > 0){ free--; out[i] = from + LIMIT.arriveLead; }
    else out[i] = k < frees.length ? Math.max(from, frees[k++]) + LIMIT.arriveLead : Infinity;
  }
  return out;
}
/** 新请求的来速（每毫秒几次提交）。a = gateRows 拼进去的那一行聚合：最新 arriveRows 行里 arriveWin 之内来了几次提交（subs）、
    取到几行（n）、最早的那行什么时候建的（first）。请求中心一次提交算一次（同一个 bid）；一次提交至少一部，按一部算是往少里估。
    老版本 App / Windows / 面板一部一部提交的（bid = 0）：同一个人 arriveBurst（10 分钟）之内的算一次（2.9 复查：以前一部算一次，
    一个人十几分钟里一部一部加了 20 部，后面两个小时里每一批都当「还会来好几部」多等十几分钟）。
    一个人一次提交 18 部不等于以后每两小时来 18 部。最新的那几行都在窗口里（来得很密，n 取满了）= 只看到了一段：按这一段跨了多久算（至少 30 分钟） */
function arriveRate(a, t){
  if (!a || !(a.subs > 0)) return 0;
  const span = a.n >= LIMIT.arriveRows && a.first > t - LIMIT.arriveWin ? Math.max(t - a.first, 30 * MIN) : LIMIT.arriveWin;
  return a.subs / span;
}
const durText = (ms) => ms < HOUR ? Math.max(1, Math.round(ms / MIN)) + ' 分钟' : Math.round(ms / HOUR * 10) / 10 + ' 小时';
/** 凑批计划：ready = 等着的（加好了追踪码，有 since、bid），pend = 还会清洗好的（长时间退避的已经去掉，有 stage、src、next、since、p、pa、w）。
    回 { need, full, by, why, beyond, first, soon, deadline }：need = 有效的凑批数；by = 预计什么时候开批（取整到分钟，App 的 ETag 不跟着秒数变）；
    beyond = 预计赶不上的几部，first = 其中最快的那一部预计什么时候清洗好（都是「一时半会儿清洗不好」的就是 0）；
    soon = 最快的那一部预计什么时候清洗好（soonGap 以内的才给，只有 1 部时用，见 gateSmart）；deadline = 最晚开批 */
function gatePlan(c, ready, pend, t){
  const cfg = c.cfg, full = gateNeed(cfg);
  /* 最晚开批 = 最早的那一部等满（请求中心 batchWait、老版本 10 分钟）：硬上限，下面的预计只是看等不等得到 */
  const deadline = Math.min(...ready.map(r => (r.since || t) + waitOf(cfg, r.bid)));
  /* 2.9 复查：离最晚开批不到 smartGain，早开也省不了几分钟 → 预计只晚 smartGain 以内的也算赶得上（多等这一会儿，赶上了一起走；
     最晚开批照样开）。原因 = 每一步还要多久是按一分钟一轮粗估的（核对整季 5 分钟、剧集下完再 6 分钟）：离最晚开批 4 分钟、
     预计 5 分钟后清洗好的那一季被当成赶不上，先开了，省下不到 4 分钟，它却要等这一批传完（估得悲观的话它本来赶得上） */
  const edge = deadline - t < LIMIT.smartGain ? deadline + LIMIT.smartGain : deadline;
  const known = [];
  let unknown = 0, beyond = 0, first = 0, near = 0, soon = 0;
  for (const at of gateEtas(c, pend, t)){
    if (at != null && at <= t + LIMIT.soonGap) soon = soon ? Math.min(soon, at) : at;
    if (at != null && at > deadline && at <= deadline + LIMIT.smartGain) near++;
    if (at == null) unknown++;                                   // 不知道多快：照 2.8 当它赶得上（最多等到最晚开批）
    else if (at <= edge) known.push(at);
    else { beyond++; if (at < Infinity) first = first ? Math.min(first, at) : at; }
  }
  known.sort((a, b) => a - b);
  const exp = known.length + unknown;
  /* 预计新来的：从提交到清洗好最少要 arriveLead，离最晚开批不到这么久才来的赶不上；向下取整（宁可少等） */
  const rate = arriveRate(c.memo.arrive, t);
  const add = Math.floor(rate * Math.max(0, deadline - t - LIMIT.arriveLead));
  const need = clamp(ready.length + exp + add, 1, full);
  const k = need - ready.length;
  /* 预计开批的时刻：等着的 + 到了的 ≥ need 的那一刻（前面的照预计一部一部到；need 跟着「预计新来的」变少）。两条路：
     · 凑满 full：前面预计赶得上的第（full − 等着的）个到的时候
     · 前面赶得上的都到了（不能有不知道多快的）、预计新来的降到 0（离最晚开批不到 arriveLead + 1 ÷ 来速）的时候 ——
       那一刻离最晚开批不到 smartGain、又有预计只晚一点的：那时不开（见上面 edge），照最晚开批
     2.9 复查：以前要靠新来的、不知道多快的才凑得满就一律写最晚开批：来得很密时 need 一轮一轮往下掉、20 分钟左右就开了，
     App 上一直写着 30 分钟 */
  let fill = t, tExp = 0;
  if (k > 0){
    const toFull = full - ready.length;
    const viaFull = toFull <= known.length ? known[toFull - 1] : Infinity;
    let viaAll = unknown ? Infinity : Math.max(known.length ? known[known.length - 1] : t, rate > 0 ? deadline - LIMIT.arriveLead - 1 / rate : t);
    if (near && deadline - viaAll < LIMIT.smartGain) viaAll = deadline;
    fill = Math.min(viaFull, viaAll, deadline);
    if (exp && !unknown) tExp = Math.min(known[known.length - 1], viaFull);   // 等的前面那几部预计什么时候到齐
  }
  const by = Math.min(deadline, Math.ceil(fill / MIN) * MIN);
  /* 一句话为什么（App 上一行放得下）：在等前面哪几部（到齐的时刻知道就带上）、预计还有几部新请求 */
  const eta = tExp && tExp < deadline ? '（约 ' + durText(tExp - t) + '）' : '';
  const wait = [exp ? '等前面 ' + exp + ' 部清洗好' + eta : '', add ? '预计还有 ' + add + ' 部新请求' : ''].filter(Boolean).join('，');
  const why = k <= 0 ? '凑够 ' + need + ' 部'
    : (need >= full ? '还差 ' + k + ' 部凑满 ' + full + ' 部：' : '所有人加起来能凑 ' + need + ' 部：') + wait;
  return { need, full, by, why, beyond, first, soon, deadline };
}
/** 智能凑批开着时，「凑够了」「等到头了」之外的几条（ready / untagged / up 的行见 gatePlan；up 带长时间退避的）。回 { why, plan }：why 不空 = 现在开。
    · 2.6 的两条退路照旧先看：前面没有还会清洗好的了；等着的这几次提交（bid）每一部都清洗好了
    · 再看有效的凑批数：等着的够 need 就开。来速只算在 need 里，所以前面没有了、这几次提交都好了的时候，来速再高也不让它多等
    · 只有 1 部、预计 soonGap（2 分钟）里还有一部清洗好：先不开（后两条都是），等它一起。原因 = 一部一批开出去，
      下一部就要等这一批传完才开下一批（一次只跑一批）。「等到头了」不受这条管：最晚开批照样开。
      2.9 复查：只在这一部进等待凑批 soloHold（4 分钟）以内这样等。原因 = 计划一轮一算、不记上一轮：「马上清洗好」的那一部老是没好
      （改名作业一直在跑、next 每轮都到了；预算不够这一轮没推进到它），而这一轮末尾那一次凑批又没看（一轮跑过 22 秒），
      这一部就一直等到最晚开批 —— 比 2.8 晚了快 30 分钟 */
function gateSmart(c, ready, untagged, up, t){
  const stuck = (x) => x.next > t + LIMIT.stuck;
  const pend = untagged.concat(up).filter(x => !stuck(x));
  const plan = gatePlan(c, ready, pend, t);
  if (!untagged.length && !up.some(x => !stuck(x))) return { why: '前面没有还会清洗好的了', plan };
  /* 和 2.6 一样：前面的那几行属于哪几次提交（长时间退避的也算没清洗好） */
  const open = new Set(up.map(x => x.bid).concat(untagged.map(r => r.bid)));
  const bids = [...new Set(ready.map(r => r.bid).filter(x => x > 0))];
  /* 赶不上的那几部：知道多久的说最快的那一部多久，都是停住了 / 推不了 / 排不上 PikPak 的就说一时半会儿清洗不好 */
  const rest = plan.beyond ? '（其余 ' + plan.beyond + ' 部' + (plan.first ? '约 ' + durText(plan.first - t) + '后才清洗好' : '一时半会儿清洗不好') + '）' : '';
  const why = bids.length && bids.every(x => !open.has(x)) ? '这' + (bids.length > 1 ? '几' : '一') + '次提交的都清洗好了'
    : ready.length >= plan.need ? '智能凑批：所有人加起来这会儿只凑得到 ' + ready.length + ' 部' + rest
    : '';
  const holdTill = ready.length === 1 ? (ready[0].since || t) + LIMIT.soloHold : 0;
  if (why && plan.soon && t < holdTill)
    return { why: '', plan: { ...plan, need: clamp(Math.max(plan.need, 2), 1, plan.full), by: Math.min(plan.deadline, Math.ceil(Math.min(plan.soon, holdTill) / MIN) * MIN),
                              why: '只有 1 部，还有 1 部马上清洗好，等它一起传' } };
  return { why, plan };
}
/** 「凑够了」「最早的一部等到头了」（2.6；不用看前面的） */
function gateFirst(cfg, ready, t){
  const need = gateNeed(cfg);
  if (ready.length >= need) return '凑够 ' + need + ' 部';
  const late = ready.find(r => t - (r.since || t) >= waitOf(cfg, r.bid));
  if (late) return '最早的一部等了 ' + Math.round((t - late.since) / MIN) + ' 分钟';
  return '';
}
/** 智能凑批要看的前面那几行（几列，不读整行；withReady = 连等待凑批的一起取：一批在传时没读过它们的整行），
    外加新请求的来速：一轮里头一回问的时候拼进同一条语句（LEFT JOIN 一行聚合，前面一行都没有也回这一行），之后用 c.memo.arrive。
    来速按编号倒着取最新 arriveRows 行（主键的范围，不读整张表）。json 先看一眼合不合法：坏了的一行不该让凑批整个出错。
    2.9 复查：多取两列 —— pa = 最后一次有进度的时刻（stDownload 记的 pat，量速度、判停住），w = 排队中的在等什么（r.d.wait：'pk' / 'hold'）；
    来速里 bid = 0 的按「谁（users 的第一个）+ 哪 10 分钟」算一次提交。还是同一条语句，不多问 */
async function gateRows(c, withReady){
  const d = await db(c.env), t = now();
  const j = (path) => `CASE WHEN json_valid(data) THEN json_extract(data, '${path}') END`;
  const rows = `SELECT stage, src, bid, next, since, ${j('$.pmax')} AS p, ${j('$.pat')} AS pa, ${j('$.wait')} AS w,
      CASE WHEN json_valid(data) THEN json_type(data, '$.tag') END AS tg
      FROM tj_req INDEXED BY tj_req_stage WHERE ${inList(withReady ? UPSTREAM.concat('ready') : UPSTREAM)}`;
  if (c.memo.arrive) return (await d.prepare(rows).all()).results || [];
  const res = (await d.prepare(`SELECT a.subs AS a_subs, a.n AS a_n, a.first AS a_first, u.* FROM
      (SELECT COUNT(DISTINCT CASE WHEN created > ? THEN (CASE WHEN bid > 0 THEN 'b' || bid
                ELSE 'u' || COALESCE(CASE WHEN json_valid(users) THEN json_extract(users, '$[0]') END, 'r' || id) || '@' || CAST(created / ${LIMIT.arriveBurst} AS INTEGER) END) END) AS subs,
              COUNT(*) AS n, MIN(created) AS first FROM tj_req WHERE id > (SELECT MAX(id) FROM tj_req) - ?) a
      LEFT JOIN (${rows}) u ON 1`).bind(t - LIMIT.arriveWin, LIMIT.arriveRows).all()).results || [];
  const a = res[0] || {};
  c.memo.arrive = { subs: Number(a.a_subs) || 0, n: Number(a.a_n) || 0, first: Number(a.a_first) || 0 };
  return res.filter(x => x.stage != null);
}
/** 这一轮开不了批（一批在传、VPS 熔断中、单个传输在跑 / 排队、还不知道传输 Worker 会不会批量…）：智能凑批开着就照样算一份凑批计划，
    给 App / 面板看（一轮最多一次，一条语句）。all = 等待凑批的整行（没读过就是 null，和前面的一起取几列）；
    wait = 为什么这一轮开不了（接在 why 后面）；until = 挡着的那件事预计什么时候完（一批在传时按它的剩余时间）：
    不传 = 没有挡着的（只是这一轮看不了），开批时刻照计划；传了、不知道（0）或者已经过了 = 不给开批时刻。
    2.9 复查：以前一批在传、rclone 没给剩余时间（或者 VPS 熔断中、作业丢了，b.d.live 停在几轮以前）时照样给凑满 / 最晚开批的时刻，
    比这一批传完还早、甚至已经过了；README 说的是「一批在传时不早于它传完」 */
async function gateShow(c, all, wait, until){
  if (c.memo.planned) return;
  c.memo.planned = 1;
  const t = now();
  const rows = await gateRows(c, !all);
  const list = all || rows.filter(x => x.stage === 'ready');
  const tagged = all ? (r) => r.d.tag !== undefined : (x) => x.tg != null;
  const ready = list.filter(tagged), untagged = list.filter(r => !tagged(r));
  if (!ready.length){ c.memo.plan = null; return; }
  const up = all ? rows : rows.filter(x => x.stage !== 'ready');
  const first = gateFirst(c.cfg, ready, t);
  const g = first ? { why: first, plan: gatePlan(c, ready, [], t) } : gateSmart(c, ready, untagged, up, t);
  const full = g.plan.full, blocked = until !== undefined, at = until > t ? Math.ceil(until / MIN) * MIN : 0;
  /* 现在就该开（只是这一轮开不了）：这一批就是等着的这几部，开批时刻 = 能开的时候（不知道就不给）；
     还在凑：开批时刻是凑满 / 最晚开批和能开的时候取晚的（挡着的那件事不知道什么时候完就不给） */
  c.memo.plan = g.why ? { need: clamp(ready.length, 1, full), full, by: at, why: g.why }
                      : { need: g.plan.need, full, by: blocked && !at ? 0 : Math.max(g.plan.by, at), why: g.plan.why };
  if (!c.memo.plan.by) delete c.memo.plan.by;
  if (wait) c.memo.plan.why += '；' + wait;
}

/** 每轮开头：问一次正在传的那一批（一个作业），传完的成员一起去核对；传完了的批次看看成员都核对、删完了没有 */
async function batchStep(c){
  const d = await db(c.env);
  /* 在 copy 的批次单独查（一般就一批）。以前和收尾中的一起取最早的 20 批：收尾中的一多（成员删 PikPak 一直出错、退避好几个小时），
     正在传的那一批（编号最大）就被挤出去了，这一轮当它不存在——又开一批、单个传输也开了、作业没人问、成员提前去核对 */
  const runs = ((await d.prepare("SELECT * FROM tj_batch WHERE ended = 0 AND stage = 'copy' ORDER BY id").all()).results || []).map(batchOf);
  const b = runs[0] || null;
  /* 排在后面、也在 copy 的（以前面板「推进一轮」和定时任务撞上时可能开出第二批）：不动，成员一直停着，
     等前面那一批传完再轮到它（batchNext） */
  c.memo.runs = runs; c.memo.copying = new Set(runs.map(x => x.id));
  c.memo.batch = b; c.slots.batch = b ? b.id : 0;
  /* 传完了的批次：看成员走到哪儿了。一条 SQL 数完每一批（几批都一样，不受一条语句 100 个参数的限制，也不会只看最早的几批） */
  const rest = (await d.prepare(`SELECT b.*, SUM(CASE WHEN r.stage IN ('copy', 'verify') THEN 1 ELSE 0 END) AS nv,
      SUM(CASE WHEN r.stage = 'purge' THEN 1 ELSE 0 END) AS np
      FROM tj_batch b LEFT JOIN tj_req r ON r.bat = b.id AND r.stage IN ('copy', 'verify', 'purge')
      WHERE b.ended = 0 AND b.stage != 'copy' GROUP BY b.id ORDER BY b.id`).all()).results || [];
  for (const x of rest){
    const st = x.nv ? 'verify' : x.np ? 'purge' : 'done';
    if (st === x.stage) continue;
    const y = batchOf(x);
    y.stage = st;
    if (st === 'done'){ y.ended = now(); await clog(c, 0, '批量 #' + y.id + ' 收尾：成员都核对、删完了（或者退回单个补传、取消了）'); }
    await saveBatch(c, y);
  }
  if (!b || depOpenUntil(c, 'vps')) return;
  /* 3.1：在 copy 的批量每轮都问（最多 2 批；以前只问最早的那一批，后面的停着等）。有作业的先问（实时进度新了，预算才算得准），
     再看没作业的要不要（重）开。库里万一多于 2 批（以前撞出来的）：编号小的 2 批先来，后面的等前面传完 */
  const two = runs.slice(0, LIMIT.maxRuns).sort((x, y) => (holdsVps(y) - holdsVps(x)) || x.id - y.id);
  for (const x of two) if (c.memo.copying.has(x.id)) await batchStepOne(c, x);
}
/** 3.4.1：这个作业跑满 slowFor 以上、近 slowFor 的平均不到 slowSpeed、照这样还要 slowEta 以上（每 5 分钟记一个点） */
function batchSlow(b, l, t){
  const ps = Array.isArray(b.d.pts) ? b.d.pts : (b.d.pts = []);
  if (!ps.length || t - ps[ps.length - 1][0] >= 5 * MIN){ ps.push([t, l.bytes]); while (ps.length > 12) ps.shift(); }
  if (!(b.d.jobAt > 0) || t - b.d.jobAt < LIMIT.slowFor) return 0;
  const p = ps.filter(x => t - x[0] >= LIMIT.slowFor).pop();
  if (!p) return 0;
  const sp = Math.max(Number(l.speed) || 0, (l.bytes - p[1]) / ((t - p[0]) / 1000));     // rclone 自己报的也慢才算
  const left = Math.max(0, (Number(l.total) || Number(b.d.total) || 0) - l.bytes);
  return sp < LIMIT.slowSpeed && left / Math.max(sp, 1) * 1000 > LIMIT.slowEta ? Math.max(sp, 1) : 0;
}
/** 批量的作业完了 / 停了：读掉的字节记在批次上（3.4.1，收尾时按大小摊给成员） */
const bBurn = (b, bytes) => { b.d.burn = (b.d.burn || 0) + Math.max(Number(bytes) || 0, b.d.cb || 0); b.d.cb = 0; delete b.d.pts; delete b.d.pt; };
/** 一批的一轮（3.1 从 batchStep 抽出来）：没作业 → 预算够就（重）开；有作业 → 问进度、看门狗、传完了去核对 */
async function batchStepOne(c, b){
  const d = await db(c.env);
  /* 3.4.1 控制台的刹车：在传的停掉，放开以后同一个 key 接着开 */
  if (c.cfg.copyHold){
    if (b.d.job){
      await stopJob(c, b.d.job);
      bBurn(b); b.d.job = 0; b.d.tryAt = 0;
      await clog(c, 0, '批量 #' + b.id + ' 停掉传输：' + holdText(c));
    } else if (b.d.wait === 'copyhold') return;
    b.d.wait = 'copyhold';
    return saveBatch(c, b);
  }
  if (b.d.wait === 'copyhold') delete b.d.wait;
  /* 还没开成（上一轮 VPS 抖了）/ 停掉重开 / 作业丢了：同一个 key 再开。
     3.1：别的批在传时，空出 relayFree（8）路以上才开，transfers = min(B, 空出的)（它自己不在 used 里：没作业的不算）；
     只有它自己时照旧马上开（单个传输最多占 vpsSlots × 4 路，空出的一般够；不够就按空出的开，至少 1 路）。
     910 说在传、作业号没接上（running）的不用看预算：同一个 key 再问，不会开第二个 */
  if (!b.d.job){
    /* 3.4：PikPak 流量用完 / Dropbox 报满：不（重）开，恢复了同一个 key 接着开 */
    if (!b.d.running){
      if (isSlow(c, 'webdav') && b.d.from !== 'pikpak' && !isSlow(c, 'native')){ b.d.from = 'pikpak'; b.d.flip = 0; } else if (isSlow(c, 'native') && b.d.from === 'pikpak' && !isSlow(c, 'webdav')){ delete b.d.from; b.d.flip = b.d.flip || 1; }      // 3.5.2
      const f = (await fullMap(c))[b.d.dst || await primaryOf(c)];
      const w = await trafficHold(c, { id: 0, d: { fromPk: b.d.from === 'pikpak', webTried: 1 } }) ? 'pktraffic' : f && f.until > now() ? 'space' : '';
      if (w){ if (b.d.wait !== w){ b.d.wait = w; await saveBatch(c, b); } return; }
    }
    /* 3.4.5：换过 PikPak 账号、这一批没在传：里面有旧账号上的就拆开（传过的先核对，来源没了的重推；没传过的直接重推） */
    if (!b.d.running && (await d.prepare(`SELECT COUNT(*) AS n FROM tj_req WHERE bat = ? AND stage = 'copy' AND json_valid(data) AND json_extract(data, '$.acct') != ?`).bind(b.id, acctOf(c.cfg) || '-').first()).n > 0 && c.cfg.pkUser)
      return relSplit(c, b);
    /* 3.4.3：在分批放行，这一批还没（重）开、比能放的多：拆开，成员各自排队（传过的先核对，没传过的回去凑批） */
    if (!b.d.running && c.memo.rel && c.memo.rel.phase !== 'open' && (b.items || []).length > 1) return relSplit(c, b);
    /* 这一轮刚有一批传完（batchDone）：下一轮再开（成员刚去核对，这一轮的预算还没重算） */
    if (c.memo.endedNow) return;
    if (!b.d.running){
      const g = budget(c, b);
      const others = g.runs.length > 0;
      if (others && g.free < Math.min(LIMIT.relayFree, g.B)){
        if (b.d.wait !== 'budget'){ b.d.wait = 'budget'; await saveBatch(c, b); }
        return;
      }
      delete b.d.wait;
      b.d.xf = clamp(Math.min(g.B, g.free), 1, 16);
    }
    return batchLaunch(c, b);
  }
  let s;
  try { s = await tf(c, 'job', { jobid: b.d.job, detail: 1 }); }
  catch (e){
    if (e.budget) throw e;
    if (e.circuit || transientErr(e) || needFix(e)) return;          // VPS 抖了、口令对不上（3.5）：下一轮再问
    s = { finished: true, success: false, error: e.message };
  }
  const t = now();
  if (s.missing || s.finished) bBurn(b, s.bytes);
  if (!s.missing && !(s.finished && PK_TRAFFIC.test(String(s.error || '')))) await relProof(c, Number(s.bytes) || 0, s.finished && s.success || Number(s.transfers) > 0, b.d.jobAt);
  if (s.missing){
    b.d.job = 0; b.d.lost = (b.d.lost || 0) + 1;
    await clog(c, 0, '批量 #' + b.id + ' 的传输作业没了（VPS 重启过？），下一轮从断点重开');
    if (b.d.lost > LIMIT.lostMax) return batchDone(c, b, { success: false, error: '传输作业一直丢（VPS 反复重启）' });
    return saveBatch(c, b);
  }
  if (!s.finished){
    const live = liveOf(s);
    if (live.bytes > (b.d.cb || 0)){ b.d.cb = live.bytes; b.d.cbAt = t; }
    /* 看门狗：一直没有新字节 = 卡住了，停掉重开（rclone copy 跳过已经传完的） */
    if (t - (b.d.cbAt || b.d.started || t) > LIMIT.copyStall){
      await stopJob(c, b.d.job);
      bBurn(b, live.bytes);
      b.d.job = 0; b.d.ctries = (b.d.ctries || 0) + 1; b.d.cb = 0;
      await clog(c, 0, '批量 #' + b.id + ' 传输 ' + Math.round(LIMIT.copyStall / MIN) + ' 分钟没有进展，停掉重开（第 ' + b.d.ctries + ' 次）');
      if (b.d.ctries >= LIMIT.copyTries) return batchDone(c, b, { success: false, error: '传输一直没有进展' });
      return saveBatch(c, b);
    }
    b.d.live = { ...live, at: t };
    if (!b.d.jobAt) b.d.jobAt = t;                     // 3.3.3 以前开的作业：从第一次问到进度算起
    /* 3.3.3 拖尾：只剩一两个文件、慢到还要 6 小时以上，连着 30 分钟 → 停掉作业，这一批照常核对：传完的先上线，没传完的单个补传
       （线上：33 GB 的 REMUX 0.1 MB/s 要传 4 天，同一批另外 9 部一直停在 87%，下一批也开不了） */
    const slow = tailSlow(b, live, t);
    if (slow){
      b.d.slowAt = b.d.slowAt || t;
      if (t - b.d.slowAt >= LIMIT.tailWait){
        const left = live.files - live.done;
        await stopJob(c, b.d.job);
        bBurn(b, live.bytes);
        delete b.d.slowAt;
        await clog(c, 0, '批量 #' + b.id + ' 只剩 ' + left + ' 个文件在传，' + (live.speed / 1048576).toFixed(1) + ' MB/s 还要约 ' + Math.round(slow / 3600) +
          ' 小时：停掉作业，这一批先核对，传完的先上线，没传完的单个补传');
        return batchDone(c, b, { finished: true, success: false, error: '最后 ' + left + ' 个文件传得太慢，单个补传' });
      }
    } else delete b.d.slowAt;
    /* 3.5.2：整个来源都慢 */
    if (!slow){
      const src = srcOf(b.d.from === 'pikpak'), files = Math.max(1, live.files - live.done), left = Math.max(0, (live.total || b.d.total || 0) - live.bytes);
      if (!b.d.pt) b.d.pt = [b.d.jobAt || t, 0];
      const per = await slowSee(c, src, 'b' + b.id, files, b.d.pt, live.bytes, left, b.d.jobAt || t);
      if (per >= 0) b.d.pt = [t, live.bytes];
      const act = slowAct(c, src, per, left);
      if (act){
        await stopJob(c, b.d.job); bBurn(b, live.bytes);
        b.d.job = 0; b.d.tryAt = 0; delete b.d.cbAt; delete b.d.live;
        await clog(c, 0, '批量 #' + b.id + '：' + SRC_NAME[src] + ' 太慢（每个文件 ' + Math.round(per / 1024) + ' KB/s），停掉，' + (act === 'switch' ? '换另一个来源重开' : '等它恢复'));
        if (act === 'hold') return batchDone(c, b, { finished: true, success: false, split: 1, error: '来源太慢，停着等' });
        return saveBatch(c, b);
      }
    }
    /* 3.4.1 整批都慢：换一次来源；换过了还慢 → 停掉，传完的先上线，剩下的单个传。
       要换到原生接口而流量用完 / 在等人机验证：不换，也不拆（拆开了走的还是同一个来源） */
    const crawl = slow || isSlow(c, b.d.from === 'pikpak' ? 'webdav' : 'native') ? 0 : batchSlow(b, live, t);      // 另一个来源整个都慢：不换
    if (crawl){
      const say = '批量 #' + b.id + ' 太慢（近 30 分钟平均 ' + (crawl / 1048576).toFixed(1) + ' MB/s）';
      const toNative = b.d.from !== 'pikpak';
      if (c.memo.pkv === undefined) c.memo.pkv = await kvGet(c.env, 'pk:verify').catch(() => null);
      if (b.d.flip){
        await stopJob(c, b.d.job);
        bBurn(b, live.bytes);
        await clog(c, 0, say + '，换过来源还是慢：停掉作业，传完的先上线，剩下的单个传');
        return batchDone(c, b, { finished: true, success: false, error: '换过来源还是太慢，单个传' });
      }
      if (!toNative || !(await pkTraffic(c)) && !(c.memo.pkv && c.memo.pkv.at)){
        await stopJob(c, b.d.job);
        bBurn(b, live.bytes);
        b.d.flip = t; b.d.job = 0; b.d.tryAt = 0; delete b.d.cbAt; delete b.d.live;
        if (toNative) b.d.from = 'pikpak'; else delete b.d.from;
        await clog(c, 0, say + '：停掉，下一轮改从' + (toNative ? ' PikPak 原生接口' : ' WebDAV') + '读（已经传完的按大小认，不重传）');
        return saveBatch(c, b);
      }
    }
    const p = b.d.pmax = Math.max(b.d.pmax || 0, batchPct(b, live));      // 只往前走（2.7，见 batchShown）
    await saveBatch(c, b);
    /* 成员的进度一条 SQL 一起改：往前走了 0.5% 以上才改（2.7：只往前，重开以后不往回跳）；
       updated 只在 App 上的百分比（第 4 步：60 + 18 × 进度，取整）变了才动，App 的 ETag 不白变 */
    await d.prepare(`UPDATE tj_req SET pct = ?, note = ?, updated = CASE WHEN ROUND(60 + 18 * pct) < ROUND(60 + 18 * ?) THEN ? ELSE updated END
        WHERE bat = ? AND stage = 'copy' AND pct + 0.005 <= ?`)
      .bind(p, '批量 #' + b.id + ' 传输到 Dropbox ' + Math.round(p * 100) + '%' + (live.speed ? ' · ' + (live.speed / 1048576).toFixed(1) + ' MB/s' : ''),
            p, t, b.id, p).run();
    return;
  }
  return batchDone(c, b, s);
}

/** 开（或者重开）这一批的作业：一次 batch-copy，key = 批次编号 */
async function batchLaunch(c, b){
  const d = await db(c.env);
  /* 这期间被取消 / 删掉 / 面板改过的成员不传了 */
  const rows = ((await d.prepare("SELECT * FROM tj_req WHERE bat = ? AND stage = 'copy'").bind(b.id).all()).results || [])
    .map(rowOf).filter(r => r.d.batch === b.id && r.d.item);
  /* 3.4.1 下载量封顶：这一批读掉的超过总大小 3 倍还没传完：不重开，去核对，缺的单个传（单个的也封顶） */
  if (rows.length && b.d.total > 0 && (b.d.burn || 0) > Math.max(LIMIT.burnMax * b.d.total, 1073741824))
    return batchDone(c, b, { finished: true, success: false, error: '重下太多次（读了 ' + gb(b.d.burn) + '，这一批才 ' + gb(b.d.total) + '）' });
  if (!rows.length){
    b.stage = 'done'; b.ended = now();
    await clog(c, 0, '批量 #' + b.id + '：成员都取消了，不传了');
    batchNext(c, b);
    return saveBatch(c, b);
  }
  b.items = rows.map(r => ({ rid: r.id, ...bItem(r) }));
  /* 上一次开作业的调用可能还没回来：70 秒内不重开（2.7 起一轮拿着租约跑完才还、有截止时刻，两轮不会撞上；留着兜底）。
     作业在跑、作业号没找到（b.d.running）：5 分钟再接一次，不用每隔一轮就让 VPS 在传 16 路的时候再列一遍 */
  if (b.d.tryAt && now() - b.d.tryAt < (b.d.running ? LIMIT.jobless : 70000)) return;
  b.d.tryAt = now();
  await saveBatch(c, b);
  /* 3.1：transfers = 开批 / 重开时按共用预算定下的 xf（没定过 = 面板的 xfers） */
  const xfers = xfOf(c, b), checkers = clamp(c.cfg.checkers || CFG_DEF.checkers, 1, 16);
  let j;
  try {
    /* 3.3.2：面板把这一批改成从 PikPak 原生接口读（b.d.from）：带上来源；已经传完的按大小认（原生接口和 WebDAV 给的修改时间不一样，
       不按大小认会把传完的全部重传一遍）。默认还是 WebDAV（原生接口量大容易惹 PikPak 风控） */
    j = await tf(c, 'batch-copy', { key: String(b.id), items: rows.map(bItem), transfers: xfers, checkers, ...(b.d.dst ? { dst: b.d.dst } : {}),
                                    ...(b.d.from === 'pikpak' ? { from: 'pikpak', sizeOnly: 1 } : b.d.flip || rows.some(r => r.d.redo) ? { sizeOnly: 1 } : {}) });
    /* 910：这一批的那一组在跑、作业号没找到（一般是上一次开作业的回答丢了）→ { jobid: 0, reused, running: 1 }。
       不是出错（2.7）：以前当「没给作业号」，每 70 秒重问一次（VPS 在传 16 路时再列一遍），面板写着出错、App 一直 0%，
       一天后还退回一个一个传，和还在跑的批量作业一起传。现在记成在传，5 分钟后同一个 key 再问（传完了它会开下一组 / 给作业号） */
    if (!j.jobid && j.reused && j.running){
      const t = now(), first = !b.d.started;
      if (!b.d.running) await clog(c, 0, '批量 #' + b.id + '：传输 Worker 说这一批在传，但没找到作业号；先当它在传，' + Math.round(LIMIT.jobless / MIN) + ' 分钟后再接作业号');
      if (first) for (const r of rows) await clog(c, r.id, '批量 #' + b.id + ' 开始传输到 Dropbox（' + rows.length + ' 部一起，' + xfers + ' 路并行）');
      b.d.running = b.d.running || t; b.d.started = b.d.started || t; b.d.tryAt = t;
      delete b.d.err; delete b.d.errSince; b.d.tries = 0;
      return saveBatch(c, b);
    }
    if (!j.jobid) throw err('传输没给作业号', { status: 502, net: 1 });
  } catch (e){
    if (e.budget) throw e;
    const t = now();
    if (e.switching){
      if (b.d.wait !== 'switch') await d.prepare("UPDATE tj_req SET note = ? WHERE bat = ? AND stage = 'copy'").bind(SW_TEXT, b.id).run();
      if (b.d.wait !== 'switch' && b.d.lost > 0) b.d.lost--;
      b.d.wait = 'switch'; b.d.tryAt = 0;
      return saveBatch(c, b);
    }      // 3.5.1
    if (e.traffic){ b.d.wait = 'pktraffic'; b.d.tryAt = 0; return saveBatch(c, b); }      // 3.4：等流量恢复再开，不退回单个
    if (e.circuit || transientErr(e) || needFix(e)){
      /* VPS 抖了：下一轮同一个 key 再开（正在跑的会被认出来，不会开出两个）。一天都开不了才退回一个一个传 */
      b.d.tries = (b.d.tries || 0) + 1; b.d.err = String(e.message || e).slice(0, 160); b.d.errSince = b.d.errSince || t;
      if (t - b.d.errSince > LIMIT.depGiveUp) return batchSingles(c, b, rows, 'VPS 一天都开不了批量传输');
      return saveBatch(c, b);
    }
    if (e.status === 409 && e.body && e.body.nofilter){
      /* 试列的时候列出了不在这一批里的东西 = rclone 不认筛选规则：一 sync 就会把整个 /auto 传过去。6 小时内都一个一个传 */
      await capsSet(c, { nofilter: now() + 6 * HOUR });
      return batchSingles(c, b, rows, '传输 Worker 的 rclone 不认筛选规则（409 nofilter），这一批改成一个一个传');
    }
    /* 老版本（没有 batch-copy：404 / 400「item 不对」）、这一批里有它不认的名字：退回一个一个传 */
    if (e.status === 404 || (e.status === 400 && /item/i.test(e.message))) await capsSet(c, { caps: ((await kvGet(c.env, 'tf:caps').catch(() => null)) || { caps: [] }).caps.filter(x => x !== 'batch') });
    return batchSingles(c, b, rows, '批量传输开不了（' + String(e.message || e).slice(0, 80) + '），这一批改成一个一个传');
  }
  const t = now(), first = !b.d.job && !b.d.started;
  /* 接上的是同一个作业：字节数接着算（看门狗不重新计时）；新开的作业从 0 算起 */
  if (!j.reused || !b.d.cbAt){ b.d.cb = 0; b.d.cbAt = t; }
  b.d.job = j.jobid; b.d.started = b.d.started || t; b.d.xfers = xfers; b.d.xf = xfers; b.d.checkers = checkers;
  if (!j.reused) await fullTry(c, b.d.dst || await primaryOf(c));
  if (!j.reused || !b.d.jobAt) b.d.jobAt = t;        // 3.3.3：这个作业什么时候开的（列完没有按它算）
  delete b.d.err; delete b.d.errSince; delete b.d.running; if (b.d.wait === 'switch') delete b.d.wait;
  if (j.total != null && !(b.d.total > 0)) b.d.total = Number(j.total) || 0;
  if (j.files != null && !(b.d.files > 0)) b.d.files = Number(j.files) || 0;
  await saveBatch(c, b);
  await clog(c, 0, '批量 #' + b.id + (j.reused ? ' 接上了正在跑的传输作业 ' + j.jobid : (first ? ' 开始传输：' : ' 重开传输：') + rows.length + ' 部一起传（' +
    xfers + ' 路并行传输、' + checkers + ' 路并发核对' + (b.d.total ? '，共 ' + gb(b.d.total) : '') + '）'));
  if (first) for (const r of rows) await clog(c, r.id, '批量 #' + b.id + ' 开始传输到 Dropbox（' + rows.length + ' 部一起，' + xfers + ' 路并行）');
}

/** 这一批开不了 / 一直开不成：成员退回一个一个传（还在 copy，下一轮照单个传输排队），这一批收尾 */
async function batchSingles(c, b, rows, why){
  const t = now();
  for (const r of rows){
    delete r.d.batch; r.bat = 0; r.next = t; r.note = '退回单个传输';
    await clog(c, r.id, why);
    c.pending.push(r);
  }
  b.stage = 'done'; b.ended = t; b.d.off = why; b.d.job = 0;
  await clog(c, 0, '批量 #' + b.id + '：' + why);
  batchNext(c, b);
  await saveBatch(c, b);
}

/** 3.4.3：分批放行时，停着没开的一批拆开 */
async function relSplit(c, b){
  if (b.d.started) return batchDone(c, b, { finished: true, success: false, split: 1, error: '拆开分批传' });
  const rows = ((await (await db(c.env)).prepare("SELECT * FROM tj_req WHERE bat = ? AND stage = 'copy'").bind(b.id).all()).results || []).map(rowOf).filter(r => r.d.batch === b.id);
  for (const r of rows){ delete r.d.batch; r.bat = 0; go(r, 'ready'); if (c.memo.rel && !acctMoved(c, r)) relWait(c, r, null); c.pending.push(r); }
  b.stage = 'done'; b.ended = now(); b.d.off = '拆开分批传';
  await clog(c, 0, '批量 #' + b.id + '：' + b.d.off + '，成员回去凑批');
  batchNext(c, b);
  await saveBatch(c, b);
}
/** 作业跑完了（成功、出错、看门狗放弃都一样）：成员一起去核对（一条一条判断，对不上的单个补传）。
    这期间取消了的：不核对、不删，日志写清楚它传到 Dropbox 的那份留在原处 */
async function batchDone(c, b, s){
  const d = await db(c.env);
  const rows = ((await d.prepare('SELECT * FROM tj_req WHERE bat = ?').bind(b.id).all()).results || []).map(rowOf);
  const t = now(), se = s.success ? '' : String(s.error || '');
  const over = PK_TRAFFIC.test(se), dst = b.d.dst || await primaryOf(c);
  if (over) await pkTrafficMark(c, se, 'rclone', b.d.from !== 'pikpak');
  if (SPACE_ERR.test(se)) await fullMark(c, dst);
  if (s.success) await fullClear(c, dst, '批量 #' + b.id + ' 传完了');
  let n = 0;
  for (const r of rows){
    if (r.stage === 'copy' && r.d.batch === b.id){
      delete r.d.batch; r.d.ctries = 0;
      if (b.d.total > 0 && b.d.burn > 0) r.d.burn = (r.d.burn || 0) + Math.round(estBytes(r) * b.d.burn / b.d.total);     // 3.4.1
      if (over || s.split || CUT.test(se) || swRecent(c)) r.d.pkt = over ? 1 : 2;      // 2 = 作业是被停掉的（3.5.1）
                                        // 3.4：流量用完停的，核对对不上时等恢复，不算补传次数
      if (!s.success && !over && B404.test(String(s.error || '')) && !PK_VERIFY.test(String(s.error || ''))) r.d.b404 = 1;   // 3.3.4：人机验证不是 404
      if (!s.success && SPACE_ERR.test(String(s.error || ''))) r.d.full = 1;     // 3.3：传到一半 Dropbox 满了，核对对不上时整部剧换
      go(r, 'verify', '批量 #' + b.id + ' 传完，等两边的列表刷新一下再核对');
      r.next = t + LIMIT.verifySettle;
      await clog(c, r.id, '批量 #' + b.id + (s.success ? ' 传完' : ' 的作业出错（' + String(s.error || '未知').slice(0, 80) + '），照样核对，缺的单个补传') + ' → 核对两端');
      c.pending.push(r); n++;
    } else if (r.stage === 'cancelled'){
      await clog(c, r.id, '批量 #' + b.id + ' 传完了：这一条已经取消，不核对、不删；它传到 Dropbox 的那份留在原处（dropbox:' + autoPath(c, r) + '）');
    }
  }
  b.d.job = 0; b.d.fin = t; b.d.ok = s.success ? 1 : 0; c.memo.endedNow = 1;
  if (!s.success) b.d.err = String(s.error || '').slice(0, 160);
  else if (b.d.total) b.d.live = { ...(b.d.live || {}), bytes: b.d.total, at: t };
  b.stage = n ? 'verify' : 'done';
  if (!n) b.ended = t;
  await clog(c, 0, '批量 #' + b.id + (s.success ? ' 传完' : ' 传输出错（' + String(s.error || '未知').slice(0, 80) + '）') + '：' + n + ' 部去核对');
  batchNext(c, b);
  await saveBatch(c, b);
}
/** WebDAV 打不开来源（PikPak 的 WebDAV 列表里没有 / 拿不到）：补传直接走原生 pikpak（3.1） */
const B404 = /failed to open source object|not found|\b404\b/i;
/** 这一批不在 copy 了（传完、退回单个传输、成员都取消了）：排在后面、也在 copy 的下一批接着占着 VPS（下一轮开它的作业），
    这一轮不凑新的一批、单个补传也接着等；一批都没有了才腾出来。以前这里直接清空，下一批还没开就又凑出一批，两个作业一起跑 */
function batchNext(c, b){
  const run = c.memo.copying;
  if (run) run.delete(b.id);
  const next = (c.memo.runs || []).find(x => x.id !== b.id && run && run.has(x.id)) || null;
  c.memo.batch = next; c.slots.batch = next ? next.id : 0;
}

/** 凑批：等着的（ready、加好了追踪码）凑够了就开一批。凑不满也不干等：
    · 最早的一部等了 batchWait（老版本 App 一部一部提交的 10 分钟）
    · 前面没有还会清洗好的了（下载 / 清洗中的都在长时间退避，或者根本没有）
    · 等着的这几次提交（bid），每一部都清洗好了或者结束了
    · （2.9 智能凑批）等着的够有效的凑批数了：所有人加起来这会儿只凑得到这几部（gateSmart / gatePlan）
    VPS 熔断中、有一批在传、单个传输还在跑或者在排队（批量里对不上的补传先传完，不然一批接一批开，它们一直排不上）：不开
    （2.9：智能凑批开着就照样算一份凑批计划给 App / 面板看，gateShow）。
    关了批量 / 传输 Worker 不会批量：等着的直接去单个传输 */
/** 3.3 开批：按先来后到一组一组看（同一部剧的几季算一组），第一个不用等的组定这一批去哪；去同一个目标的组跟进来，最多 max 部 */
function planBatch(sm, sorted, max){
  const units = [], at = new Map();
  for (const r of sorted){ const k = groupKey(r); if (!at.has(k)){ at.set(k, units.length); units.push({ key: k, rows: [] }); } units[at.get(k)].rows.push(r); }
  let dst = '', why = '';
  const take = [];
  for (const u of units){
    if (take.length >= max) break;
    const p = placeGroup(sm, u.key);
    if (p.wait){ why = why || p.wait; continue; }
    if (dst && p.dst !== dst) continue;
    dst = p.dst;
    commitPlace(sm, u.key, p);
    take.push(...u.rows.slice(0, max - take.length));
  }
  return { dst, take, why };
}
async function batchGate(c){
  /* batch === undefined = 这一轮没问成在传的批次（batchStep 出错）：不知道有没有一批在传，不开 */
  if (c.memo.gated || c.memo.batch === undefined) return;
  const cfg = c.cfg, smart = smartOn(cfg);
  const showErr = (e) => console.error('凑批计划：', e && e.message);     // 只是给 App 看的，算不成不耽误这一轮
  let relay = null;
  if (c.memo.batch){
    /* 一批在传：3.1 起它收尾时（空出 relayFree 路以上）可以接着开下一批（relayCheck）；接不了就不开。
       2.9：下一批的凑批计划照样算（开批时刻不早于这一批传完：按它的剩余时间，不知道就不给。
       2.9 复查：rclone 没给剩余时间、b.d.live 停在好几轮以前（VPS 熔断中、作业丢了没更新）算出来已经过了的，都是「不知道」） */
    relay = relayCheck(c);
    if (!relay.ok){
      if (smart){
        const b = relay.b || c.memo.batch, l = b.d.live;
        await gateShow(c, null, relay.why, l && l.eta != null ? (l.at || now()) + l.eta * 1000 : 0).catch(showErr);
      }
      return;
    }
  }
  const d = await db(c.env), t = now();
  const all = ((await d.prepare("SELECT * FROM tj_req WHERE stage = 'ready' ORDER BY since, id LIMIT 200").all()).results || []).map(rowOf);
  const ready = all.filter(r => r.d.tag !== undefined && !acctMoved(c, r));      // 3.4.1：换过 PikPak 账号的先去重推（advance）
  c.memo.gateSaw = ready.length;                     // 一个加好追踪码的都没有：这一轮末尾不用再来一次（除非这一轮刚加好）
  /* 3.4：PikPak 流量用完：不开批，等着（不算出错） */
  const over = await trafficHold(c) || (cfg.copyHold ? holdText(c) : '');
  /* until：挡着开批的那件事预计什么时候完（VPS 熔断到几点）；0 = 不知道（单个传输在传 / 排队）；不传 = 没有挡着的（2.9 复查，见 gateShow） */
  const show = (wait, until) => smart ? gateShow(c, all, wait, until).catch(showErr) : undefined;
  if (!ready.length) return;
  if (over){ c.memo.gated = 1; return show(over, 0); }
  if (depOpenUntil(c, 'vps')) return show('传输（VPS）暂时不可用，恢复了再开', depOpenUntil(c, 'vps'));
  const caps = await tfCaps(c);
  if (cfg.batch === false || (caps.known && !caps.batch)){
    const why = cfg.batch === false ? '批量传输关了' : '传输 Worker 不会批量传输（老版本，或者 rclone 不认筛选规则）';
    for (const r of ready.slice(0, LIMIT.perTick)){ go(r, 'copy'); await clog(c, r.id, why + '：直接传'); c.pending.push(r); }
    c.memo.gated = 1;
    return;
  }
  if (!caps.known || c.n > c.max - 3) return show('');
  /* 3.3.7：单个传输在传：看共用预算（和接力一样），空出 relayFree 路以上就开，transfers = 空出的；不够才等 */
  let soloXf = 0;
  if (c.slots.vps.used > 0){
    const g = budget(c), need = Math.min(LIMIT.relayFree, g.B);
    if (g.free < need) return show((relay ? relay.why + '；' : '') + '单个传输在传（空出 ' + g.free + ' 路，要 ' + need + ' 路），空出来再开', 0);
    soloXf = clamp(Math.min(g.B, g.free), 1, 16);
  }
  /* 排着队的单个传输（补传、老路的；长时间退避的不算）：等它们先传完。3.3.7：等人机验证、等空间的不算（它们不是在等路数）；
     单个传输的名额已经满了也不等（排队的反正要等在传的传完）。+bat：别用 bat 的索引（bat = 0 差不多是整张表），走 stage 的 */
  if (c.slots.vps.used < c.slots.vps.max){
    const solo = await d.prepare(`SELECT COUNT(*) AS n FROM tj_req WHERE stage = 'copy' AND +bat = 0 AND next <= ?
        AND COALESCE(json_extract(data, '$.job'), 0) = 0
        AND COALESCE(json_extract(data, '$.wait'), '') NOT IN ('pkverify', 'space', 'crawl', 'pktraffic', 'auth', 'burn', 'copyhold', 'release', 'pkslow')`).bind(t + LIMIT.stuck).first();
    if (solo && solo.n) return show((relay ? relay.why + '；' : '') + '排队的单个传输先传，传完再开', 0);
  }
  /* 3.4.3：在分批放行：按放行的顺序，最多开还能放的那几部（轮到的单个传输的名额先留出来）；试的时候不等凑满 */
  const rel = c.memo.rel;
  let room = Infinity;
  if (rel){
    room = relRoom(c);
    room -= rel.wait.slice(0, room).filter(r => r.stage === 'copy').length;
    if (room < 1){ c.memo.gated = 1; return show(relText(rel.why) + '（' + rel.wait.length + ' 部在排）', 0); }
  }
  const why0 = rel && rel.phase !== 'open' ? relText(rel.why) + '，先放 ' + Math.min(room, ready.length) + ' 部' : await gateWhy(c, all, ready);
  if (!why0) return;
  /* 3.1 接力开的：原因里写上前一批只剩几个在传、这一批开几路 */
  const why = relay ? why0 + '；' + relay.why : why0;
  const xf = relay ? relay.xf : (soloXf || budgetOf(cfg));
  c.memo.plan = null;                                // 2.9：开了 = 等着的已经走了，这一轮记下的凑批计划作废
  const max = Math.min(clamp(cfg.batchMax || CFG_DEF.batchMax, 1, LIMIT.batchMax), room);
  const sorted = rel ? relSort(ready.slice()) : ready.slice().sort((a, b) => (a.since || 0) - (b.since || 0) || b.users.length - a.users.length || a.id - b.id);
  let pick = sorted.slice(0, max), dst = '';
  /* 3.3 多个 Dropbox：一部剧一组（同一部剧的几季算一组），第一个不用等的组定这一批去哪（主 Dropbox 优先），
     后面去同一个目标、装得下的组跟进来；去别的目标的下一批再开；都装不下就不开 */
  const sm = await spaceModel(c);
  if (sm && sm.unknown) return show('还不知道各 Dropbox 剩多少，问到了再开', 0);
  if (sm && sm.single){
    /* 3.4：只有一个目标：按先来后到，装得下的进这一批；装不下的接着等（写清楚差多少），不挡后面小的 */
    const f = (await fullMap(c))[sm.primary], pin0 = sm.pinnedOn[sm.primary] || 0;
    let why1 = '';
    const fit = (list) => {                                // 报过满的：先放一部去试
      sm.pinnedOn[sm.primary] = pin0;
      const got = [];
      for (const r of list){
        if (got.length >= (f ? 1 : max)) break;
        const need = estBytes(r), own = r.d.cstart ? need : 0, w = soloFull(sm, need, own);
        if (w){ why1 = why1 || w; continue; }
        sm.pinnedOn[sm.primary] += need - own;
        got.push(r);
      }
      return got;
    };
    pick = fit(sorted);
    /* 3.4.1：先来先进，装不下全部时看看小的先进能不能多进几部 */
    if (why1 && !f){ const p2 = fit(sorted.slice().sort((x, y) => estBytes(x) - estBytes(y))); if (p2.length > pick.length) pick = p2; }
    if (why1) c.memo.dstFull = why1;
    if (!pick.length) return show(why1, 0);
  } else if (sm){
    const plan = planBatch(sm, sorted, max);
    if (!plan.take.length){ c.memo.dstFull = plan.why || 'Dropbox 都满了'; return show(c.memo.dstFull, 0); }
    pick = plan.take; dst = plan.dst;
  }
  /* 3.3.10：挑中的成员里名字开头只剩标点的，开批之前先补上标题（等待凑批那一步可能还没轮到它就被挑走了） */
  for (const r of pick) await fixHeadless(c, r).catch(e => { if (e.budget) throw e; });
  /* 在库里也挡住：在 copy 的批次还是这一轮看到的那几批（3.1：以前是「一批都没有」，现在接力时是「还是那一批」，
     所以同时最多 maxRuns 批）。2.6 的面板「推进一轮」不拿租约，和定时任务撞上时两边都走到这儿；2.7 起面板也拿租约，这里留着兜底 */
  const seen = c.memo.copying.size, src1 = isSlow(c, 'webdav') && !isSlow(c, 'native') ? { from: 'pikpak' } : {};      // 3.5.2：WebDAV 慢的时候新的批量走原生接口
  const res = await d.prepare(`INSERT INTO tj_batch (stage, items, data, created, updated) SELECT ?, ?, ?, ?, ?
      WHERE (SELECT COUNT(*) FROM tj_batch WHERE ended = 0 AND stage = 'copy') = ? AND ? < ?`)
    .bind('copy', JSON.stringify(pick.map(r => ({ rid: r.id, ...bItem(r) }))), JSON.stringify({ why, xf, ...(dst ? { dst } : {}), ...src1 }), t, t, seen, seen, LIMIT.maxRuns).run();
  if (!(res.meta && res.meta.changes)){
    /* 另一边刚开了一批：这一轮不开，也当它在传（单个传输接着排队，那一批的成员停着） */
    const xs = ((await d.prepare("SELECT * FROM tj_batch WHERE ended = 0 AND stage = 'copy' ORDER BY id").all()).results || []).map(batchOf);
    for (const o of xs) if (!c.memo.copying.has(o.id)){ c.memo.runs.push(o); c.memo.copying.add(o.id); }
    if (!c.memo.batch && xs.length){ c.memo.batch = xs[0]; c.slots.batch = xs[0].id; }
    c.memo.gated = 1;
    return;
  }
  const id = res.meta.last_row_id;
  for (const r of pick){
    go(r, 'copy', '批量 #' + id + '：开始传输');
    r.bat = id; r.d.batch = id; r.next = t + LIMIT.memberPark; delete r.d.wait;
    if (dst){                                        // 3.2：成员都记下这一批的目标（补传、核对、发行检查都用它）
      /* 3.3：之前在别的 Dropbox 上传过一半的（整组换过来的）：新的这份核对一致以后删旧的 */
      if (r.d.dst && r.d.dst !== dst && (r.d.cstart || r.d.rode || r.d.vtries)){ const dr = (r.d.drops || []).filter(x => x !== dst); if (!dr.includes(r.d.dst)) dr.push(r.d.dst); r.d.drops = dr; }
      r.d.dst = dst; r.d.dstAt = t;
    }
    await clog(c, r.id, '凑批：进批量 #' + id + '（' + pick.length + ' 部一起传，' + why + '）');
    c.pending.push(r);
  }
  relTook(c, pick.map(r => r.id));
  await flush(c);                                    // 先记下成员，再开作业（开了作业没记下来，下一轮同一个 key 再开也不会开出两个）
  const b = batchOf({ id, stage: 'copy', items: '[]', data: JSON.stringify({ why, xf, ...(dst ? { dst } : {}), ...src1 }), created: t, updated: t, ended: 0 });
  c.memo.runs.push(b); c.memo.copying.add(id);
  if (!c.memo.batch){ c.memo.batch = b; c.slots.batch = id; }
  c.memo.gated = 1;
  c.memo.launch = { id, items: pick.length, why, xf };
  await clog(c, 0, '凑批：批量 #' + id + '，' + pick.length + ' 部（' + why + '）');
  await batchLaunch(c, b);
}
/** 一批在传时能不能接着开下一批（3.1 接力）。全部成立才行：在 copy 的少于 maxRuns 批；在 copy 的都开起来了、实时进度都是新的
    （每轮 batchStep 刚问过）；共用预算空出 relayFree（8）路以上。（没有排队 / 在跑的单个传输、别的凑批条件在 batchGate 里照旧看。）
    回 { ok, why, xf = min(B, 空出的), b = 挡着的那一批 }。纯计算，不发请求 */
function relayCheck(c){
  const t = now(), runs = (c.memo.runs || []).filter(b => c.memo.copying && c.memo.copying.has(b.id));
  const first = c.memo.batch || runs[0];
  const old = { ok: false, why: '批量 #' + (first ? first.id : '?') + ' 在传，传完再开下一批', b: first };
  if (!runs.length) return { ok: true, why: '', xf: budgetOf(c.cfg) };
  if (runs.length >= LIMIT.maxRuns) return { ...old, why: '批量 ' + runs.map(b => '#' + b.id).join('、') + ' 在传，传完一批再开下一批' };
  const stale = runs.find(b => !holdsVps(b) || !liveFresh(b, t));
  if (stale) return { ...old, b: stale, why: '批量 #' + stale.id + ' 在传，传完再开下一批' };
  const g = budget(c);
  const left = runs.map(b => inflight(c, b, t)).reduce((a, x) => a + x, 0);
  const known = runs.every(b => Number(b.d.live.files) > 0 && listed(b, b.d.live, t));
  if (g.free < Math.min(LIMIT.relayFree, g.B)){
    return known ? { ...old, why: '批量 #' + first.id + ' 在传（还有 ' + left + ' 个文件在传，空出 ' + g.free + ' 路，要 ' + Math.min(LIMIT.relayFree, g.B) + ' 路才接着开下一批）' } : old;
  }
  return { ok: true, xf: clamp(Math.min(g.B, g.free), 1, 16),
           why: '批量 #' + first.id + ' 只剩 ' + left + ' 个文件在传，空出 ' + g.free + ' 路，下一批接着开' };
}
async function gateWhy(c, all, ready){
  const cfg = c.cfg, t = now();
  const first = gateFirst(cfg, ready, t);
  if (first) return first;
  /* 刚进 ready、下一轮才加追踪码的也算「还会清洗好的」（不然差一部凑满的时候先开了一批小的） */
  const untagged = all.filter(r => r.d.tag === undefined);
  /* 2.9 智能凑批：前面的那几行（几列）和来速同一条语句取（顶替下面 2.8 的那一条）；这一轮不开就把计划记下，跟着 tick:last 给 App 看 */
  if (smartOn(cfg)){
    const g = gateSmart(c, ready, untagged, await gateRows(c, false), t);
    c.memo.plan = g.why ? null : g.plan;
    return g.why;
  }
  const up = (await (await db(c.env)).prepare(`SELECT bid, COUNT(*) AS n, SUM(CASE WHEN next > ? THEN 1 ELSE 0 END) AS stuck
      FROM tj_req WHERE stage IN (${UPSTREAM.map(() => '?').join(',')}) GROUP BY bid`).bind(t + LIMIT.stuck, ...UPSTREAM).all()).results || [];
  if (!untagged.length && !up.some(x => x.n > (x.stuck || 0))) return '前面没有还会清洗好的了';
  /* 还没清洗好的（下载 / 清洗中，或者刚进来还没加追踪码）属于哪几次提交 */
  const open = new Set(up.map(x => x.bid).concat(untagged.map(r => r.bid)));
  const bids = [...new Set(ready.map(r => r.bid).filter(x => x > 0))];
  if (bids.length && bids.every(x => !open.has(x))) return '这' + (bids.length > 1 ? '几' : '一') + '次提交的都清洗好了';
  return '';
}
/** 凑批进度（App 的 /app/flow、我的请求里 ready 那几条的 wait、面板）：等着几部、要几部、最早的什么时候进来、最晚什么时候开。
    2.9 智能凑批开着：need = 定时任务算的有效的凑批数（「已凑 x / need」说的是实话），多给 full（固定的凑批数 batchMin）、
    why（一句话为什么是这个数），launchBy = 预计什么时候开（凑满的时刻和最晚开批取早的；一批在传时不早于它传完）。
    计划跟着 tick:last 存（每轮写一次，不多写），这里只多读一行；比 gateFresh 旧（定时任务没在跑）、还没算过就照 2.8 给。
    关了智能凑批：和 2.8 一模一样（字段也一样） */
async function gateInfo(env, cfg){
  const w = (cfg.batchWait || CFG_DEF.batchWait) * MIN;
  const g = await (await db(env)).prepare(`SELECT COUNT(*) AS n, MIN(since) AS oldest, MIN(since + CASE WHEN bid > 0 THEN ? ELSE ? END) AS lb
      FROM tj_req WHERE stage = 'ready'`).bind(w, Math.min(w, LIMIT.oldWait)).first();
  const out = { ready: (g && g.n) || 0, need: gateNeed(cfg) };
  if (!smartOn(cfg)){
    if (out.ready){ out.oldest = g.oldest || 0; if (out.ready < out.need) out.launchBy = g.lb || 0; }
    return out;
  }
  const full = out.need;
  out.full = full;
  if (!out.ready) return out;
  out.oldest = g.oldest || 0;
  const last = await kvGet(env, 'tick:last').catch(() => null);
  const p = last && last.gate && now() - (Number(last.at) || 0) < LIMIT.gateFresh ? last.gate : null;
  if (!p){ if (out.ready < out.need) out.launchBy = g.lb || 0; return out; }
  /* 那一轮之后又有等着的（面板重试的）：比计划的多，这一批就是它们（最多 full） */
  out.need = clamp(Math.max(Number(p.need) || 0, Math.min(out.ready, full)), 1, full);
  if (p.by) out.launchBy = Number(p.by) || 0;
  if (p.why) out.why = String(p.why).slice(0, 120);
  return out;
}

/** 就绪以后接着追踪追踪码（v2.3）：工作人员把它挪去哪儿了。30 分钟一轮，一次问完（最多 40 条），最多追 30 天。
    只改 data（不动 updated：App 上「最近」的时间不跳）；哪儿都找不到连着 trackLost 次（改了名 / 删了）就不追了 */
async function trackHomes(env, c){
  if (c.cfg.tagNames === false || depOpenUntil(c, 'stream') || c.n >= c.max - 2) return;
  if (!(await lease(env, 'track', LIMIT.trackEvery - 30000))) return;
  const d = await db(env);
  /* 往后翻（2.7）：游标存在 tj_kv 的 track:cur（结束时刻 since + 编号），一次 40 条，不满 40 条就从头再来。
     以前每次挑最新的 40 条（按 updated），还在 /auto 的不写，下一次又是这 40 条，更早的（工作人员挪走的那些）从来轮不到。
     沿着 tj_req_stage(stage, since) 从游标往后读，读够 40 条就停：done 的 since 就是结束的时刻，30 天以前的一行都不读
     （按主键翻的话，每从头来一次都要把 30 天以前的历史再读一遍） */
  const cur = (await kvGet(env, 'track:cur').catch(() => null)) || {};
  const cs = Number(cur.since) || 0, ci = Number(cur.id) || 0;
  const list = ((await d.prepare(`SELECT * FROM tj_req INDEXED BY tj_req_stage WHERE stage = 'done' AND since >= ? AND NOT (since = ? AND id <= ?)
      AND json_extract(data, '$.tag') != '' AND json_extract(data, '$.home') IS NULL ORDER BY since, id LIMIT ?`)
    .bind(Math.max(cs, now() - LIMIT.trackDays), cs, ci, LIMIT.trackBatch).all()).results || []).map(rowOf);
  const last = list[list.length - 1];
  const nextCur = list.length < LIMIT.trackBatch ? { since: 0, id: 0 } : { since: last.since || 0, id: last.id };
  if (!list.length){ if (cs || ci) await kvPut(env, 'track:cur', nextCur).catch(() => {}); return; }
  let s;
  try { s = await streamSync(c, [], false, list.map(r => String(r.id))); }
  catch (e){ if (e.budget) throw e; return; }
  if (s.off || !s.where) return;
  await kvPut(env, 'track:cur', nextCur).catch(() => {});
  const stmts = [];
  for (const r of list){
    const w = s.where[String(r.id)];
    if (w && w.auto){ if (!r.d.tmiss) continue; r.d.tmiss = 0; }
    else if (w){
      r.d.home = { path: w.path, at: now() }; delete r.d.tmiss;
      await clog(c, r.id, '工作人员已归档：' + w.path + '（按追踪码 ' + r.d.tag + ' 找到的）');
    } else {
      r.d.tmiss = (r.d.tmiss || 0) + 1;
      if (r.d.tmiss < LIMIT.trackLost) { /* 片库的列表可能慢一点，下一轮再找 */ }
      else {
        r.d.home = { gone: 1, at: now() };
        await clog(c, r.id, '片库里哪儿都找不到追踪码 ' + r.d.tag + '（可能改了名或删了），不再追踪');
      }
    }
    stmts.push(d.prepare('UPDATE tj_req SET data = ?, rev = rev + 1 WHERE id = ? AND rev = ?').bind(JSON.stringify(r.d), r.id, r.rev));
  }
  if (stmts.length) await d.batch(stmts);
}

/** 一轮。2.7：租约带主人、跑完就还（以前 55 秒、从不还，一轮跑过 55 秒下一分钟的定时任务就拿到租约，两轮推进同一条：
    开两个 rclone 作业、推两次）；面板的「立即跑一轮」（force）只跳过「暂停」，租约照样要拿，拿不到回 { busy }。
    一轮有截止时刻（c.end，见 xfetch），跑不过租约 */
async function tick(env, opt = {}){
  const t = now();
  let cfg = await loadCfg(env);
  /* 3.4：带时间的暂停到点了：自己恢复 */
  if (cfg.paused && cfg.pausedUntil > 0 && cfg.pausedUntil <= t){
    cfg = await saveCfg(env, { paused: false });
    await logMsg(env, 0, '暂停到点了，定时任务自己恢复');
  }
  /* 3.5：刹车到点自己放开（3.4 写的没有 until：按 24 小时） */
  if (cfg.copyHold && cfg.copyHold.until !== 0 && t > (cfg.copyHold.until || cfg.copyHold.at + LIMIT.holdHours * HOUR)){
    const why = cfg.copyHold.why;
    cfg = await saveCfg(env, { copyHold: null });
    await logMsg(env, 0, '「传输先停着」到点了，自己放开（' + why + '）');
  }
  if (cfg.paused && !opt.force) return { paused: 1 };
  const owner = t.toString(36) + '.' + Math.random().toString(36).slice(2, 10);
  if (!(await lease(env, 'tick', LIMIT.tickLease, owner))) return { busy: 1 };
  try { return await tickRun(env, cfg, t); }
  finally { await unlease(env, 'tick', owner).catch(e => console.error('还租约失败：', e && e.message)); }
}
async function tickRun(env, cfg, t){
  /* 3.5：先试着写一下：D1 写不进去的时候这一轮什么都不做。不然推送、传输都发出去了、结果没存下，下一轮再来一遍（推出好几份没人管的下载） */
  try { await (await db(env)).batch([env.DB.prepare("UPDATE tj_kv SET v = v WHERE k = 'tick'")]); }
  catch (e){ console.error('D1 写不进去，这一轮不做：', e && e.message); return { nodb: 1 }; }
  const c = context(env, cfg);
  c.end = c.t0 + LIMIT.tickEnd;
  c.health = await loadHealth(env);
  c.logs = []; c.pending = [];
  await loadSlots(c);
  await relLoad(c);
  c.memo.swAt = ((await kvGet(env, 'tf:switch').catch(() => null)) || {}).at || 0;      // 3.5.1
  const d = await db(env);
  const out = { done: 0, steps: [], due: 0 };
  try {
    /* 批量传输（2.6）：先问一次正在传的那一批（一个作业，传完的成员一起去核对），再看要不要开下一批。
       开批 / 退回单个传输的这几条先写进去，下面挑到期的时候看到的就是新的 */
    try { await batchStep(c); await batchGate(c); }
    catch (e){ if (!e.budget) console.error('批量传输：', e && e.message); }
    await flush(c);
    const rows = (await d.prepare(`SELECT * FROM tj_req INDEXED BY tj_req_stnext WHERE stage IN (${ACTIVE.map(() => '?').join(',')}) AND next <= ? ORDER BY next ASC LIMIT 60`)
      .bind(...ACTIVE, now()).all()).results || [];
    const list = schedule(rows);
    out.due = list.length;
    await prefetch(c, list).catch(e => { if (!e.budget) throw e; });
    for (const r of list){
      if (out.done >= LIMIT.perTick || now() - c.t0 > LIMIT.tickMs || c.n >= c.max - 3) break;
      const from = r.stage;
      const held = { pk: from === 'download', vps: from === 'copy' && !!r.d.job };
      const heldCost = held.vps ? costOf(r) : 0;          // 推进前就算好：推进里 forget() 会删掉 kind，之后再算会把文件当成文件夹（3.1.2 审查）
      const heldNative = held.vps && !!r.d.fromPk;
      const sig = appSig(r);
      await advance(c, r);
      /* 3.5：别睡过总时限（歇着的可能一睡 7 天） */
      if (r.since > 1e12 && r.stage !== 'release' && !ENDED.includes(r.stage) && !r.d.batch) r.next = Math.min(r.next || 0, Math.max(now(), r.since + (GIVE_AS[r.d.wait] === 'pk_traffic' ? LIMIT.trafficMax : LIMIT.stageMax)));
      r.touch = appSig(r) !== sig;                     // App 看到的变了才动 updated（2.7，见 saveStmt）
      if (r.stage === 'ready' && r.d.tag !== undefined) c.memo.fresh = 1;   // 这一轮加好了追踪码（或者醒过来）的等待凑批
      c.slots.pk.used += (r.stage === 'download' ? 1 : 0) - (held.pk ? 1 : 0);
      c.slots.vps.used += (r.stage === 'copy' && r.d.job ? 1 : 0) - (held.vps ? 1 : 0);
      c.slots.vpsCost += (r.stage === 'copy' && r.d.job ? costOf(r) : 0) - heldCost;
      c.slots.native = (c.slots.native || 0) + (r.stage === 'copy' && r.d.job && r.d.fromPk ? 1 : 0) - (heldNative ? 1 : 0);
      if (r.stage !== from) clog(c, r.id, STAGE_TEXT[from] + ' → ' + STAGE_TEXT[r.stage]);
      c.pending.push(r);
      out.steps.push({ id: r.id, from, to: r.stage, note: r.note });
      out.done++;
      if (c.pending.length >= 6) await flush(c);
    }
    /* 这一轮刚加好追踪码、凑得上的：这一轮就开批（不用等下一轮）。开头那一次一个加好追踪码的都没看到、
       这一轮也没有新加好的：不再查一遍（空转的每一轮少读一次） */
    await flush(c);
    if (!c.memo.gated && (!c.memo.batch || relayCheck(c).ok) && (c.memo.gateSaw !== 0 || c.memo.fresh) && now() - c.t0 < LIMIT.tickMs){
      try { await batchGate(c); }
      catch (e){ if (!e.budget) console.error('凑批：', e && e.message); }
    }
  } finally {
    await flush(c).catch(e => console.error('写入失败：', e && e.message));
    if (c.healthDirty){ await kvPut(env, 'health', c.health).catch(() => {}); c.healthDirty = false; }
  }
  /* 就绪以后的追踪（v2.3）：放在最后，用剩下的子请求和时间 */
  if (now() - c.t0 < LIMIT.tickMs){
    try { await libNudge(env, c); await trackHomes(env, c); await flush(c); }
    catch (e){ if (!e.budget) console.error('追踪：', e && e.message); }
  }
  /* 片库认的剧集区（2.8）：这一轮谁都没问到片库、记着的又旧过 6 小时（或者从来没问过）→ 顺手问一次（只读；熔断中、预算不够不问）。
     2.8 复查：和追踪一样只在这一轮的 22 秒之内。原因 = 它的只读超时是 30 秒（只受 95 秒的截止时刻管），一轮已经用了 50 秒、
     片库又慢（列 Dropbox 要 8–16 秒，老版本更久），这一轮就跑过 60 秒，下一分钟的定时任务拿不到租约、回 busy —— 可有可无的事耽误了正事 */
  if (now() - c.t0 < LIMIT.tickMs) await stSubCheck(c);
  /* 3.4：流量用完了的探一下；平时问额度、空间；外面的问题好了的放回去。都是可有可无的，用剩下的子请求和时间 */
  if (now() - c.t0 < LIMIT.tickMs){
    try {
      const k = await trafficStep(c);
      if (k) out.traffic = k;
      await slowStep(c);
      await pkSpace(c, true); await pkQuota(c);
      const n = await revive(c);
      if (n) out.revived = n;
    } catch (e){ if (!e.budget) console.error('流量 / 额度：', e && e.message); }
    await flush(c).catch(e => console.error('写入失败：', e && e.message));
  }
  /* 3.3.11：「要人机验证」的记号还挂着：自己探一次原生接口（30 分钟最多一次；这一轮的 22 秒之内才探，最多等 60 秒） */
  if (now() - c.t0 < LIMIT.tickMs){
    try { const pr = await pkProbe(c); if (pr){ out.pkProbe = pr; await flush(c); } }
    catch (e){ if (!e.budget) console.error('PikPak 自检：', e && e.message); }
  }
  if (c.healthDirty) await kvPut(env, 'health', c.health).catch(() => {});
  /* 每小时清一次（3.5；以前日志靠碰运气清，过期的 tj_kv、收尾的批次从来不清） */
  if (await lease(env, 'sweep', HOUR).catch(() => false)){
    for (const [q, ...a] of [['DELETE FROM tj_log WHERE id < (SELECT MAX(id) - 4000 FROM tj_log)'], ['DELETE FROM tj_kv WHERE exp > 0 AND exp < ?', now() - DAY],
      ['DELETE FROM tj_batch WHERE ended > 0 AND id < (SELECT MAX(id) - ? FROM tj_batch)', LIMIT.keepBatches]]) await d.prepare(q).bind(...a).run().catch(e => console.error('清理：', e && e.message));
  }
  out.fetches = c.n; out.over = c.over || 0; out.ms = now() - c.t0; out.slots = c.slots; out.batch = c.memo.launch || null;
  /* 2.9：这一轮算的凑批计划跟着 tick:last 存（gateInfo 给 App / 面板用；不多写一次）。没算（关了智能凑批、没有等着的、这一轮开了批）就不带 */
  const p = c.memo.plan;
  if (p) out.gate = { need: p.need, full: p.full, ...(p.by ? { by: p.by } : {}), why: p.why };
  await kvPut(env, 'tick:last', { at: t, done: out.done, due: out.due, fetches: c.n, over: out.over, ms: out.ms, batch: out.batch,
                                  ...(out.gate ? { gate: out.gate } : {}), ...(c.memo.dstFull ? { dstFull: c.memo.dstFull } : {}) }).catch(() => {});
  return out;
}

/* ══════════════════════════════════════════════════════════════════
   给 App 看的进度
   ══════════════════════════════════════════════════════════════════ */
function stepProgress(r){
  switch (r.stage){
    case 'download': return clamp(r.pct, 0, 1);
    case 'clean': return 0.3;
    case 'check': return 0.25 + (r.d.org ? 0.15 : 0);
    case 'rename': return 0.6 + 0.4 * clamp(r.pct, 0, 1);
    case 'ready': return 0;                       // 2.6：等待凑批 = 刚进第 4 步（60%），开始传了才往前走
    case 'copy': return 0.9 * clamp(r.pct, 0, 1);
    case 'verify': return 0.94;
    case 'purge': return r.d.purged ? 0.99 : 0.98;
    default: return 0;
  }
}
/** 3.5 给 App 的「为什么在等」（可选字段，老版本 App 不认）：只说大概，不带网盘、版本、内部步骤。App 按 hintCode 用自己的话（中英） */
const HINT = { queue: '正在排队，轮到后会自动继续', busy: '暂时繁忙，恢复后会自动继续', source: '正在等待来源，时间可能较长', nores: '暂时没有可用的资源，有了会自动添加', nores_end: '暂时没有可用的资源' };
function hintOf(r, state){
  if (state === 'failed') return revCode(r) === 'nores' ? (nextRev(r).at ? 'nores' : 'nores_end') : '';
  if (state !== 'active') return '';
  const w = r.d.wait || '';
  if (['release', 'vps', 'pk'].includes(w) || r.stage === 'ready' && !w) return 'queue';
  if (w || r.d.errs > 2) return 'busy';
  if (r.stage === 'download' && now() - (r.d.pat || r.since || 0) > 30 * MIN) return 'source';
  return '';
}
/** 一条请求的进度。internal = 控制面板用：多带内部说明（note）、当前规格、试过几个。
    给 App 的不带这些——用户不该看到推到哪个网盘、哪个版本、下载出了什么错 */
function view(r, internal, gate, raw){
  /* 3.5：失败了可是自己马上（一天内）还会再来的，App 上先当还在进行：不来回报「未能添加」；「没资源」照实说 */
  if (!internal && !raw && r.stage === 'failed' && revCode(r) !== 'nores'){
    const a = nextRev(r);
    if (a.at && a.at < Math.max(now(), r.since || 0) + DAY + HOUR){
      const v = view({ ...r, stage: r.d.lastStage && STEP_OF[r.d.lastStage] ? r.d.lastStage : 'queued', bat: 0, d: { ...r.d, wait: 'again' } }, false, gate);
      return v;
    }
  }
  const state = r.stage === 'done' ? 'done' : r.stage === 'failed' ? 'failed' : r.stage === 'cancelled' ? 'cancelled' : 'active';
  /* 失败 / 取消停在出事的那一步 */
  const at = state === 'active' || state === 'done' ? r.stage : (r.d.lastStage || 'queued');
  const step = STEP_OF[at] || 1;
  const pct = state === 'done' ? 100 : Math.round(((step - 1) + (state === 'active' ? stepProgress(r) : 0)) / 5 * 100);
  const out = { id: r.id, src: r.src, tmdb: r.tmdb, season: r.season || 0, title: r.title || '', year: r.year || '', poster: r.poster || '',
           stage: r.stage, state, step, steps: 5, pct, label: STEP_LABELS[step - 1], created: r.created || 0, updated: r.updated || 0 };
  /* 2.6（可选字段，老版本 App 不认也没关系）：bid = 请求中心哪一次提交的；batch = 正在哪一批批量传输里；
     wait = 等待凑批的：等着几部、要几部 */
  if (r.bid > 0) out.bid = r.bid;
  if (r.bat > 0 && ['copy', 'verify', 'purge'].includes(r.stage)) out.batch = r.bat;
  if (r.stage === 'ready' && gate) out.wait = { ready: gate.ready, need: gate.need };
  if (!internal){ const h = hintOf(r, state); if (h){ out.hintCode = h; out.hint = HINT[h]; } }
  if (internal){
    out.note = r.note || '';
    out.spec = r.d.cur ? { res: r.d.cur.res || '', labels: r.d.cur.labels || [], size: r.d.cur.size || '' } : null;
    out.tries = (r.d.tried || []).length;
  }
  return out;
}

/** 这几部 / 这几季最新的那条请求（key = tmdb:season）。cap（2.8）：/app/years 一个源一次最多 8 年 × 40 部，
    多于 90 个改用 json_each 一个参数（D1 一条语句最多绑 100 个参数），照样走 tj_req_tmdb，还是一条语句 */
async function latestFor(env, src, ids, cap = 90){
  ids = [...new Set(ids.map(Number).filter(n => n > 0))].slice(0, cap);
  if (!ids.length) return new Map();
  const d = await db(env);
  const res = ids.length > 90
    ? await d.prepare('SELECT * FROM tj_req WHERE src = ? AND tmdb IN (SELECT value FROM json_each(?)) ORDER BY id DESC').bind(src, JSON.stringify(ids)).all()
    : await d.prepare(`SELECT * FROM tj_req WHERE src = ? AND tmdb IN (${ids.map(() => '?').join(',')}) ORDER BY id DESC`).bind(src, ...ids).all();
  const m = new Map();
  for (const x of res.results || []){
    const k = x.tmdb + ':' + (x.season || 0);
    if (!m.has(k)){ const v = view(rowOf(x)); delete v.hint; delete v.hintCode; m.set(k, v); }      // 目录里不带「为什么在等」（会随时间变，白白换 ETag）
  }
  return m;
}
/** 一部片 / 剧集的「最要紧」那条：进行中的优先，其次最新的 */
function pickFor(m, id){
  let best = null;
  for (const [k, v] of m){
    if (!k.startsWith(id + ':')) continue;
    if (!best || (v.state === 'active' && best.state !== 'active') || (v.state === best.state && v.id > best.id)) best = v;
  }
  return best;
}

/* ── 账户：得真实存在 ──
   新账户（security.cuven.us，2026-12-14 起 App 用它）：带的是账户编号 u_…（姓名可以重名、可以改），问 /v1/users/<编号>/exists；
   老账户（check.cuven.us，网页版切过去以前）：带的是用户名，问 /check/<用户名> */
const ACCOUNT_ID = /^u_[A-Za-z0-9_-]{8,40}$/;
async function userOK(env, name){
  if (!name || name.length > 64 || /[\/\\\x00-\x1f]/.test(name)) return false;
  const isId = ACCOUNT_ID.test(name);
  const k = 'u:' + (isId ? name : name.toLowerCase());
  if (await kvGet(env, k)) return true;
  const c = context(env, CFG_DEF, 4);
  const url = isId
    ? base(env, 'SECURITY_BASE', 'https://security.cuven.us') + '/v1/users/' + encodeURIComponent(name) + '/exists'
    /* 和 App 以前登录时同一个接口：/check/<用户名> → { exists }（老账户可能没有 username_ 账户档，不能拿它判断） */
    : base(env, 'ACCOUNT_BASE', 'https://check.cuven.us') + '/check/' + encodeURIComponent(name);
  const r = await xfetch(c, url, {}, 10000);
  if (r.status === 404) return false;
  if (!r.ok) throw err('暂时核对不了账户，稍后再试', { status: 503 });
  const j = await readJSON(r);
  const ok = !!(j && j.exists === true);
  if (ok) await kvPut(env, k, 1, 7 * DAY);
  return ok;
}

async function createReq(env, user, body, admin){
  const src = body.src === 'tv' ? 'tv' : body.src === 'movie' ? 'movie' : '';
  const id = parseInt(body.id, 10) || 0;
  const season = src === 'tv' ? Math.max(1, parseInt(body.season, 10) || 0) : 0;
  if (!src || !id) return json({ error: '要 src（movie / tv）和 id（TMDB 编号）' }, 400);
  if (src === 'tv' && !(parseInt(body.season, 10) > 0)) return json({ error: '剧集要说明第几季' }, 400);
  const d = await db(env);
  const cfg = await loadCfg(env);
  const t = now();
  /* 同一部 / 同一季已经在进行中：跟上 */
  const live = rowOf(await d.prepare(`SELECT * FROM tj_req WHERE src = ? AND tmdb = ? AND season = ? AND stage NOT IN ('done','failed','cancelled')`)
    .bind(src, id, season).first());
  if (live){
    if (!live.users.includes(user)){
      /* 跟上（2.7）：不动 rev（rev 只给面板的操作用；以前 rev + 1，这一轮正在推进它的那一次存不进去，挪过的文件 / 开过的作业下一轮再做一遍）。
         updated 照改（App 的 ETag 跟着变）。一条 SQL 原地加人，和请求中心一次提交的一样：两个人同时跟上不会丢一个 */
      await d.prepare(`UPDATE tj_req SET users = json_insert(users, '$[#]', ?), updated = ? WHERE id = ? AND json_array_length(users) < 50
          AND NOT EXISTS (SELECT 1 FROM json_each(tj_req.users) WHERE value = ?)`).bind(user, t, live.id, user).run();
      live.users.push(user);
    }
    return json({ request: view(live), joined: 1 });
  }
  /* 刚失败过：一天之内用户不能重开（面板上随时能重试） */
  if (!admin){
    const last = rowOf(await d.prepare(`SELECT * FROM tj_req WHERE src = ? AND tmdb = ? AND season = ? AND stage = 'failed' ORDER BY id DESC LIMIT 1`)
      .bind(src, id, season).first());
    if (last && t - (last.updated || 0) < LIMIT.refail){
      if (!last.users.includes(user))
        await d.prepare('UPDATE tj_req SET users = ? WHERE id = ?').bind(JSON.stringify([...last.users, user].slice(-50)), last.id).run();
      return json({ request: view(last, false, null, 1), failedRecently: 1 });
    }
    const mine = await d.prepare(`SELECT COUNT(*) AS n FROM tj_req INDEXED BY tj_req_stage WHERE ${CAPPED_SQL}
      AND EXISTS (SELECT 1 FROM json_each(tj_req.users) WHERE value = ?)`).bind(user).first();
    if ((mine && mine.n) >= cfg.userCap) return json({ error: '你同时进行中的请求已经有 ' + cfg.userCap + ' 个了，等它们传完再来', cap: 'user' }, 429);
    const all = await d.prepare(`SELECT COUNT(*) AS n FROM tj_req INDEXED BY tj_req_stage WHERE ${CAPPED_SQL}`).first();
    if ((all && all.n) >= cfg.globalCap) return json({ error: '现在排队的请求太多了，稍后再来', cap: 'global' }, 429);
  }
  /* 先问一遍影片库：有资源才收下（顺便拿到片名和海报） */
  const c = context(env, cfg, 6);
  let v;
  try { v = await lbVersions(c, src, id, season); }
  catch (e){
    if (e.status === 404) return json({ error: '影片库里没有这部片', none: 1 }, 404);
    return json({ error: '暂时连不上影片库，稍后再试' }, 503);
  }
  const want = admin && src === 'tv' ? clamp(parseInt(body.want, 10) || 0, 0, 999) : 0;
  v.items = wantOf(v.items, want);
  if (!v.items.length) return json({ error: want ? '没有写着 ' + want + ' 集以上的整季资源' : src === 'tv' ? '这一季还没有可用的整季资源' : '这部片还没有可用的资源', none: 1 }, 404);
  const data = { vers: v.items.map(x => ({ tid: x.tid, t: String(x.title || '').slice(0, 200), mb: x.mb || 0, size: x.size || '',
                   res: x.res || '', labels: (x.labels || []).slice(0, 6), total: x.total || 0 })), versAt: t, tried: [],
                 ...(admin && Number(body.force) === 1 ? { dup: 0 } : {}), ...(want ? { want } : {}) };      // 3.4.1 force：不核对片库里有没有（补缺的集）
  try {
    const res = await d.prepare(`INSERT INTO tj_req (src, tmdb, season, title, year, poster, users, stage, pct, note, data, created, updated, since, next)
      VALUES (?, ?, ?, ?, ?, ?, ?, 'queued', 0, ?, ?, ?, ?, ?, ?)`)
      .bind(src, id, season, v.title || '', String(v.year || ''), v.poster || '', JSON.stringify([user]), STAGE_TEXT.queued,
            JSON.stringify(data), t, t, t, t).run();
    const r = await getReq(env, res.meta.last_row_id);
    await logMsg(env, r.id, (admin ? '面板' : user) + ' 请求添加：' + (v.title || id) + (season ? ' 第 ' + season + ' 季' : ''));
    return json({ request: view(r), created: 1 });
  } catch (e){
    /* 两个人同时点：唯一索引挡住了后来的，跟上先来的那条 */
    const again = rowOf(await d.prepare(`SELECT * FROM tj_req WHERE src = ? AND tmdb = ? AND season = ? AND stage NOT IN ('done','failed','cancelled')`)
      .bind(src, id, season).first());
    if (again) return json({ request: view(again), joined: 1 });
    throw e;
  }
}

/** 请求篮里的一条（2.6）：src / id / season 认得才收；片名、年份、海报只是占位（① 问影片库时换成索引里的） */
function basketItem(x){
  x = x && typeof x === 'object' ? x : {};
  const src = x.src === 'tv' ? 'tv' : x.src === 'movie' ? 'movie' : '';
  const id = parseInt(x.id, 10) || 0, sn = parseInt(x.season, 10) || 0;
  const out = { src: src || String(x.src || '').slice(0, 10), id, season: src === 'tv' ? sn : 0 };
  if (!src || id <= 0 || id > 1e9 || (src === 'tv' && (sn < 1 || sn > 999))) return { ...out, bad: 1 };
  const text = (v, n) => String(v == null ? '' : v).replace(/[\x00-\x1f]/g, ' ').trim().slice(0, n);
  const poster = text(x.poster, 300);
  return { ...out, key: src + ':' + id + ':' + out.season, title: text(x.title, 200), year: text(x.year, 8),
           poster: /^(\/[\w.\-]+|https:\/\/[^\s"'<>]+)$/.test(poster) ? poster : '' };
}
/** 提交组编号（bid）：一次提交一个，从 1 开始（tj_kv 里一条 SQL 原子地加一） */
async function nextBid(d){
  const r = await d.prepare(`INSERT INTO tj_kv (k, v, exp) VALUES ('bid:seq', '1', 0)
      ON CONFLICT(k) DO UPDATE SET v = CAST(CAST(tj_kv.v AS INTEGER) + 1 AS TEXT) RETURNING v`).first();
  return parseInt(r && r.v, 10) || 1;
}
const KEY_SQL = "(src || ':' || tmdb || ':' || season)";
/** 请求中心按「确认」（2.6）：一次提交整个请求篮。一组 SQL 做完，不一条一条问影片库（版本留给 ① 去问，没有资源的在那一步失败）：
    · 已经在进行中的跟上（joined）；一天之内失败过的拿回那条（failedRecently）；超了限额的（limit）；认不得的（invalid）；其余新建（created）
    · 同一次提交的记同一个 bid：凑批时「这一次提交的都清洗好了」就不用干等凑满 16 部
    · 匹配用一个 json_each 参数（D1 一条语句最多绑 100 个参数）；新建用 INSERT OR IGNORE 再查一遍：两个人同时提交同一部，
      唯一索引挡住后来的那条（D1 的 batch 是一个事务，用普通 INSERT 撞一条整个回滚），后来的跟上先来的 */
async function createBatch(env, user, body){
  const cfg = await loadCfg(env);
  const list = body && Array.isArray(body.items) ? body.items : null;
  const max = clamp(cfg.basketMax || CFG_DEF.basketMax, 1, LIMIT.basketMax);
  if (!list || !list.length) return json({ error: '正文是 { items: [{ src, id, season }] }' }, 400);
  if (list.length > max) return json({ error: '一次最多提交 ' + max + ' 部', max }, 400);
  const d = await db(env);
  const t = now();
  const items = list.map(basketItem);
  const good = [];                                   // 篮子里重复的：按第一次出现的那条算
  for (const x of items) if (!x.bad && !good.some(y => y.key === x.key)) good.push(x);
  const keyOf = (x) => x.src + ':' + x.tmdb + ':' + (x.season || 0);
  const liveQ = `SELECT * FROM tj_req WHERE stage NOT IN ('done','failed','cancelled') AND ${KEY_SQL} IN (SELECT value FROM json_each(?))`;
  const keys = JSON.stringify(good.map(x => x.key));
  const res = new Map();
  let bid = 0;
  if (good.length){
    const live = new Map(((await d.prepare(liveQ).bind(keys).all()).results || []).map(x => [keyOf(x), rowOf(x)]));
    /* 刚失败过：一天之内用户不能重开（面板上随时能重试） */
    const failed = new Map();
    for (const x of (await d.prepare(`SELECT * FROM tj_req WHERE stage = 'failed' AND updated > ? AND ${KEY_SQL} IN (SELECT value FROM json_each(?))
        ORDER BY id DESC`).bind(t - LIMIT.refail, keys).all()).results || []) if (!failed.has(keyOf(x))) failed.set(keyOf(x), rowOf(x));
    /* 限额：这个人的、全部的（等发行的不算），一条语句数完 */
    const cnt = await d.prepare(`SELECT COUNT(*) AS n, SUM(CASE WHEN EXISTS (SELECT 1 FROM json_each(tj_req.users) WHERE value = ?) THEN 1 ELSE 0 END) AS mine
        FROM tj_req INDEXED BY tj_req_stage WHERE ${CAPPED_SQL}`).bind(user).first();
    let mine = (cnt && cnt.mine) || 0, all = (cnt && cnt.n) || 0;
    const make = [], join = [], refail = [];
    for (const x of good){
      const l = live.get(x.key);
      if (l){ res.set(x.key, { result: 'joined', row: l }); join.push(x.key); continue; }
      const f = failed.get(x.key);
      if (f){ res.set(x.key, { result: 'failedRecently', row: f }); if (!f.users.includes(user)) refail.push(f.id); continue; }
      if (mine >= cfg.userCap){ res.set(x.key, { result: 'limit', cap: 'user' }); continue; }
      if (all >= cfg.globalCap){ res.set(x.key, { result: 'limit', cap: 'global' }); continue; }
      mine++; all++; make.push(x); res.set(x.key, { result: 'created' });
    }
    bid = await nextBid(d);
    const stmts = [];
    if (make.length) stmts.push(d.prepare(`INSERT OR IGNORE INTO tj_req (src, tmdb, season, title, year, poster, users, stage, pct, note, data,
        created, updated, since, next, bid)
      SELECT json_extract(value, '$.src'), json_extract(value, '$.id'), json_extract(value, '$.season'), json_extract(value, '$.title'),
             json_extract(value, '$.year'), json_extract(value, '$.poster'), ?, 'queued', 0, ?, ?, ?, ?, ?, ?, ? FROM json_each(?)`)
      .bind(JSON.stringify([user]), STAGE_TEXT.queued, JSON.stringify({ vers: [], versAt: 0, tried: [] }), t, t, t, t, bid,
            JSON.stringify(make.map(x => ({ src: x.src, id: x.id, season: x.season, title: x.title, year: x.year, poster: x.poster })))));
    /* 跟上的、和别人同时提交被唯一索引挡下来的：把这个人加进 users（已经在里面的不动） */
    const joinKeys = join.concat(make.map(x => x.key));
    /* 不动 rev（2.7）：定时任务存的时候不写 users，不会把这个人盖掉；rev + 1 反倒让这一轮正在推进它的那一次存不进去 */
    if (joinKeys.length) stmts.push(d.prepare(`UPDATE tj_req SET users = json_insert(users, '$[#]', ?), updated = ?
        WHERE stage NOT IN ('done','failed','cancelled') AND ${KEY_SQL} IN (SELECT value FROM json_each(?))
          AND json_array_length(users) < 50 AND NOT EXISTS (SELECT 1 FROM json_each(tj_req.users) WHERE value = ?)`)
      .bind(user, t, JSON.stringify(joinKeys), user));
    if (refail.length) stmts.push(d.prepare(`UPDATE tj_req SET users = json_insert(users, '$[#]', ?)
        WHERE id IN (SELECT value FROM json_each(?)) AND json_array_length(users) < 50
          AND NOT EXISTS (SELECT 1 FROM json_each(tj_req.users) WHERE value = ?)`).bind(user, JSON.stringify(refail), user));
    if (make.length) stmts.push(d.prepare(`INSERT INTO tj_log (rid, at, msg) SELECT id, ?, ? || CASE WHEN title != '' THEN title ELSE CAST(tmdb AS TEXT) END
        || CASE WHEN season > 0 THEN ' 第 ' || season || ' 季' ELSE '' END FROM tj_req WHERE bid = ? AND created = ?`)
      .bind(t, user + ' 请求添加（请求中心一次提交 ' + make.length + ' 部）：', bid, t));
    if (stmts.length) await d.batch(stmts);
    /* 再查一遍：新建的拿到编号；被别人抢先建了的算跟上 */
    const after = new Map(((await d.prepare(liveQ).bind(keys).all()).results || []).map(x => [keyOf(x), rowOf(x)]));
    for (const x of good){
      const v = res.get(x.key), row = after.get(x.key);
      if (v.result === 'created') res.set(x.key, row ? { result: row.bid === bid && row.created === t ? 'created' : 'joined', row } : { result: 'invalid' });
      else if (v.result === 'joined' && row) v.row = row;
      else if (v.result === 'failedRecently' && !v.row.users.includes(user)) v.row.users.push(user);
    }
  }
  /* 跟上的有已经在等待凑批的：一样带上 wait（等着几部、要几部） */
  const gate = [...res.values()].some(v => v.row && v.row.stage === 'ready') ? await gateInfo(env, cfg) : null;
  return json({ bid, items: items.map(x => {
    const base = { src: x.src, id: x.id, season: x.season };
    if (x.bad) return { ...base, result: 'invalid' };
    const v = res.get(x.key);
    return { ...base, result: v.result, ...(v.cap ? { cap: v.cap } : {}), ...(v.row ? { request: view(v.row, false, gate, v.result === 'failedRecently') } : {}) };
  }) });
}

/* ══════════════════════════════════════════════════════════════════
   App 接口
   ══════════════════════════════════════════════════════════════════ */
function slimItem(x, src){
  return { id: x.id, src, title: x.title || '', year: x.year || '', poster: x.poster || '', vote: x.vote || 0,
           res: x.res || '', hb: x.hb || 0, rb: x.rb || 0, own: x.own ? 1 : 0 };
}
async function appCatalog(env, Q){
  const want = ['movie', 'tv', 'all'].includes(Q.get('src')) ? Q.get('src') : 'all';
  const q = (Q.get('q') || '').trim().slice(0, 80);
  /* 2.6：按年份（App「全部影片」的可申请那一边：2026 → 2020 一年一节）。影片库的 /api/catalog 本来就认 year */
  const year = (Q.get('year') || '').trim();
  const byYear = /^(19|20)\d\d$/.test(year);
  /* 2.8：按年份列、没明说 min 的：min = 0。一年的清单要全部（「全部影片」），不是评分 6 分以上的那一小撮
     （以前和首页一样默认 6：冷门的、新上的、评分人数不到 50 的整年都看不到） */
  const qs = new URLSearchParams({ own: Q.get('own') === 'hide' ? 'hide' : 'all',
    sort: ['new', 'vote', 'hot', 'spec'].includes(Q.get('sort')) ? Q.get('sort') : 'new',
    page: String(clamp(parseInt(Q.get('page') || '1', 10) || 1, 1, 500)),
    min: Q.get('min') != null ? String(Number(Q.get('min')) || 0) : (q || byYear ? '0' : '6') });
  if (q) qs.set('q', q);
  if (byYear) qs.set('year', year);
  /* 2.8.1：按年份列带 ystrict=1，要影片库只给这一年上映的（以前它按「任何一个发行帖的年份」筛，一页里大半是别的年份的）。
     老版本影片库不认它：照旧回宽的，App 照旧在本机按年份筛。只看 year 像不像年份：搜索带了 year 也带（只在这一年上映的里搜） */
  if (byYear) qs.set('ystrict', '1');
  const c = context(env, CFG_DEF, 6);
  const srcs = want === 'all' ? ['movie', 'tv'] : [want];
  const pages = await Promise.all(srcs.map(s => lb(c, '/api/catalog?src=' + s + '&' + qs).then(j => ({ s, j })).catch(e => ({ s, e }))));
  if (pages.every(p => p.e)) return json({ error: '暂时连不上影片库' }, 503);
  const lists = pages.map(p => (p.j && p.j.items || []).map(x => slimItem(x, p.s)));
  /* 两个源交替排：搜索结果里电影和剧集都看得到 */
  const items = [];
  for (let i = 0; i < Math.max(0, ...lists.map(l => l.length)); i++) for (const l of lists) if (l[i]) items.push(l[i]);
  for (const s of srcs){
    const m = await latestFor(env, s, items.filter(x => x.src === s).map(x => x.id));
    for (const it of items) if (it.src === s){ const v = pickFor(m, it.id); if (v) it.req = v; }
  }
  const meta = pages.filter(p => p.j).map(p => p.j);
  return json({ items, page: +qs.get('page'), pages: Math.max(0, ...meta.map(m => m.pages || 0)),
                total: meta.reduce((s, m) => s + (m.total || 0), 0) }, 200, { 'cache-control': 'private, max-age=30' });
}
async function appDetail(env, Q){
  const src = Q.get('src') === 'tv' ? 'tv' : 'movie';
  const id = parseInt(Q.get('id') || '', 10) || 0;
  if (!id) return json({ error: '要 id（TMDB 编号）' }, 400);
  const season = src === 'tv' ? parseInt(Q.get('season') || '0', 10) || 0 : 0;
  const c = context(env, CFG_DEF, 4);
  let v;
  try { v = await lbVersions(c, src, id, season); }
  catch (e){
    if (e.status === 404) return json({ id, src, known: 0, count: 0, seasons: [], season: 0, req: null, reqs: {} });
    return json({ error: '暂时连不上影片库' }, 503);
  }
  const items = v.items || [];
  const m = await latestFor(env, src, [id]);
  const reqs = {};
  for (const [k, r] of m) reqs[k.split(':')[1]] = r;
  return json({ id, src, known: 1, title: v.title || '', original: v.original || '', year: String(v.year || ''), poster: v.poster || '',
    seasons: v.seasons || [], season: v.season || 0, count: items.length,
    req: reqs[String(src === 'tv' ? (v.season || season) : 0)] || null, reqs }, 200, { 'cache-control': 'private, max-age=15' });
}
/* ── App「全部影片」（2.8）：GET /app/years —— 每一年、电影 / 剧集各一份目录第一页，一次回齐 ──
   以前 App 一年一个源各问一次 /app/catalog（7 年 × 2 = 14 个来回，每个都单独查一遍 D1 的请求进度）。现在一次：
   · 影片库的目录页并行去问（同时最多 6 个，Workers 一次调用同时开的连接就这么多），一次调用最多 16 个子请求（8 年 × 2），
     最多等 20 秒（一轮的截止时刻那套：剩的不到 5 秒的不发）；哪一格没问到就是 { error: 1 }，别的照回
   · 请求进度一个源只查一次 D1（latestFor，json_each 一个参数），不是一年一次
   · 拼好的回包放进 Cache API（key = 参数 + 这一个小时 + 版本，放到用到的格子里最早过期的那一格为止，最多 5 分钟）；带弱 ETag，没变回 304
   · 2.8 复查：影片库的目录页另外一格（源 + 年份）一份缓存（yearsCells），什么参数都共用 —— 见 yearsCells
   条目和 /app/catalog 一样（slimItem + req）。own = hide、min = 0、sort = new、ystrict = 1（2.8.1）：一年的全部（只要这一年上映的）、片库里还没有的、新的在前 */
function yearsQuery(Q){
  const thisYear = new Date(now()).getUTCFullYear();
  /* 2.8 复查：年份只认今年往前 8 年到明年（App 按本机日历「今年往前数 7 年」，跨年那几个小时会比这边早 / 晚一年），
     再早 / 再晚的夹到这一段里。原因：/app/years 不要口令（App 问它不带用户名头），以前 from / to 随便给，每换一个窗口就是
     一次缓存落空、14–16 个影片库子请求；现在这一段一共 10 年 × 2 个源 = 20 格，目录页一格一份缓存，5 分钟里影片库最多被问 20 次 */
  const lo = thisYear - LIMIT.yearsMax, hi = thisYear + 1;
  const yr = (k) => { const v = (Q.get(k) || '').trim(); return /^(19|20)\d\d$/.test(v) ? clamp(Number(v), lo, hi) : 0; };
  let to = yr('to') || thisYear, from = yr('from') || to - (LIMIT.yearsDef - 1);
  if (from > to) [from, to] = [to, from];
  if (to - from + 1 > LIMIT.yearsMax) from = to - LIMIT.yearsMax + 1;          // 超过 8 年：只要最近的 8 年
  from = Math.max(from, lo);
  const src = ['movie', 'tv', 'all'].includes(Q.get('src')) ? Q.get('src') : 'all';
  const per = clamp(parseInt(Q.get('per') || '', 10) || LIMIT.yearsPer, 1, LIMIT.yearsPerMax);
  return { src, from, to, per, srcs: src === 'all' ? ['movie', 'tv'] : [src] };
}
/** 同时最多 n 个，结果按原来的顺序 */
async function pool(n, jobs){
  const out = new Array(jobs.length);
  let i = 0;
  await Promise.all(Array.from({ length: Math.min(n, jobs.length) }, async () => { while (i < jobs.length){ const k = i++; out[k] = await jobs[k](); } }));
  return out;
}
/** 一格还新鲜吗：问到的放 5 分钟，没问到的（{ error }）30 秒 */
const cellLife = (x) => (x.error ? LIMIT.yearsCachePartial : LIMIT.yearsCache) * 1000;
const cellFresh = (x, t) => !!(x && x.at && t - x.at < cellLife(x));
/** 影片库的目录页（2.8 复查）：一格（源 + 年份）一份，都放在 Cache API 的同一条里（key 只带这一个小时和版本号，不带 per / src / from / to）。
    原因：以前只缓存拼好的回包，key 带 per（1–40）、src、from / to，换一个参数就落空一次、重新问影片库 14–16 次（每一次也在影片库的
    源闸门前排队，和定时任务的推送抢），/app/years 又不要口令；现在不管什么参数，同一格 5 分钟里只问一次（没问到的 30 秒）。
    一格存第一页的前 40 部（per 最多 40）、第一页一共几部（n，算 next 用）、pages、total；过期的格子写回去时扔掉。
    Cache API 出错就当没有缓存（workers.dev 上没有：每次现问），绝不因此让请求失败。cells 给的是这一次要的格子（新的年份在前） */
async function yearsCells(env, request, ctx, cache, cells){
  let store = {}, skey = '';
  if (cache){
    try {
      skey = new URL('/app/years/cells?h=' + Math.floor(now() / HOUR) + '&v=' + encodeURIComponent(VER), request ? request.url : 'https://tj.cuven.us').toString();
      const hit = await cache.match(skey);
      const v = hit ? await hit.json() : null;
      if (v && v.cells && typeof v.cells === 'object') store = v.cells;
    } catch { skey = ''; }
  }
  const t = now();
  const need = cells.filter(x => !cellFresh(store[x.k], t));
  if (!need.length) return store;
  const c = context(env, CFG_DEF, LIMIT.yearsMax * 2);
  c.end = c.t0 + LIMIT.yearsMs;
  /* 2.8.1：带 ystrict=1（只要这一年上映的，同 /app/catalog）；缓存 key 带版本号（VER），部署前缓存的宽格子换了版本就不再用。
     格子不记影片库筛没筛严：要先部署影片库 v7.3 再部署这一版，反过来的话影片库升级以后宽格子还要用到过期（最多 5 分钟，见 README） */
  const qs = (yr) => new URLSearchParams({ own: 'hide', min: '0', sort: 'new', page: '1', year: String(yr), ystrict: '1' });
  const got = await pool(6, need.map(x => () => lb(c, '/api/catalog?src=' + x.s + '&' + qs(x.yr)).then(j => ({ j }), e => ({ e }))));
  const at = now();
  need.forEach((x, i) => {
    const g = got[i];
    if (g.e){ store[x.k] = { at, error: 1 }; return; }
    const all = Array.isArray(g.j.items) ? g.j.items : [];
    store[x.k] = { at, items: all.slice(0, LIMIT.yearsPerMax).map(it => slimItem(it, x.s)), n: all.length,
                   pages: Number(g.j.pages) || 0, total: Number(g.j.total) || 0 };
  });
  if (cache && skey){
    const keep = {};
    for (const [k, v] of Object.entries(store)) if (cellFresh(v, at)) keep[k] = v;
    try {
      const put = Promise.resolve(cache.put(skey, new Response(JSON.stringify({ cells: keep }), { headers: { 'content-type': 'application/json; charset=utf-8',
        'cache-control': 'public, max-age=' + LIMIT.yearsCache } }))).catch(() => {});
      if (ctx && ctx.waitUntil) ctx.waitUntil(put); else await put;
    } catch {}
  }
  return store;
}
async function appYears(env, Q, request, ctx){
  const y = yearsQuery(Q);
  const inm = request && request.headers.get('if-none-match');
  const h = { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'private, max-age=60' };
  const reply = (body, tag) => (inm && inm === tag) ? new Response(null, { status: 304, headers: { ...h, etag: tag } })
                                                    : new Response(body, { headers: { ...h, etag: tag } });
  /* Cache API：本区域的边缘缓存（workers.dev 上没有，match 永远落空，照常现拼）。出错就当没有缓存，绝不因此让请求失败 */
  let cache = null, key = '';
  try {
    cache = typeof caches !== 'undefined' && caches.default ? caches.default : null;
    key = new URL('/app/years?src=' + y.src + '&from=' + y.from + '&to=' + y.to + '&per=' + y.per +
                  '&h=' + Math.floor(now() / HOUR) + '&v=' + encodeURIComponent(VER), request ? request.url : 'https://tj.cuven.us').toString();
    const hit = cache ? await cache.match(key) : null;
    if (hit) return reply(await hit.text(), hit.headers.get('etag') || '');
  } catch { cache = null; }

  const cells = [];
  for (const s of y.srcs) for (let yr = y.to; yr >= y.from; yr--) cells.push({ s, yr, k: s + ':' + yr });
  const store = await yearsCells(env, request, ctx, cache, cells);
  if (cells.every(x => store[x.k].error)) return json({ error: '暂时连不上影片库' }, 503);
  const years = {};
  for (let yr = y.to; yr >= y.from; yr--) years[yr] = {};
  for (const x of cells){
    const v = store[x.k];
    if (v.error){ years[x.yr][x.s] = { error: 1 }; continue; }
    /* next：接着用 /app/catalog 翻哪一页（影片库一页 42 部，per 最多 40）：第一页没给全 → 1（App 按 src-id 去重），
       还有第二页 → 2，没有了 → 0 */
    years[x.yr][x.s] = { items: (v.items || []).slice(0, y.per).map(it => ({ ...it })), page: 1, pages: v.pages || 0, total: v.total || 0,
                         next: (v.n || 0) > y.per ? 1 : v.pages > 1 ? 2 : 0 };
  }
  /* 请求进度：一个源一次（这个源所有年份的条目一起查），不是一年一次。
     2.8 复查：新的年份在前拼。以前 for…in 按数字从小到大、最早的一年在前 —— 测试放的那一部恰好在前 90 个里，cap 退回 90 也测不出来，
     真退回了砍掉的是今年、去年的（App 最先看的那几节没了请求进度）。现在万一被砍，砍的是最早的几年 */
  for (const s of y.srcs){
    const list = [];
    for (let yr = y.to; yr >= y.from; yr--){ const cell = years[yr][s]; if (cell && cell.items) list.push(...cell.items); }
    if (!list.length) continue;
    const m = await latestFor(env, s, list.map(it => it.id), LIMIT.yearsMax * LIMIT.yearsPerMax);
    for (const it of list){ const v = pickFor(m, it.id); if (v) it.req = v; }
  }
  const out = { years, src: y.src, from: y.from, to: y.to, per: y.per };
  const tag = 'W/"' + md5(JSON.stringify(out)).slice(0, 20) + '"';          // ETag 不算 at：缓存过期重拼、内容没变照样 304
  const body = JSON.stringify({ ...out, at: now() });
  if (cache){
    /* 放到用到的格子里最早过期的那一格为止（有格子没问到的就是 30 秒以内），最多 5 分钟：回包里的数不会比目录页的缓存还旧 */
    const t = now();
    const ttl = clamp(Math.min(...cells.map(x => Math.floor((store[x.k].at + cellLife(store[x.k]) - t) / 1000))), 1, LIMIT.yearsCache);
    try {
      const put = Promise.resolve(cache.put(key, new Response(body, { headers: { 'content-type': 'application/json; charset=utf-8', etag: tag,
        'cache-control': 'public, max-age=' + ttl } }))).catch(() => {});
      if (ctx && ctx.waitUntil) ctx.waitUntil(put); else await put;
    } catch {}
  }
  return reply(body, tag);
}
/** 我的请求。带 ETag：App 每 30 秒问一次，没变就回 304（不带正文） */
async function appRequests(env, user, request){
  const t = now();
  /* 2.7：分两段，都走 tj_req_stage(stage, since)：进行中的 + 30 天内结束的（结束的那一刻 since 就是结束的时间）。
     以前 json_each 加 OR 用不上索引，App 每 30 秒（批量传输时每 5 秒）把整张 tj_req 读一遍，历史越多越贵（D1 按读了几行算） */
  const mineQ = 'EXISTS (SELECT 1 FROM json_each(tj_req.users) WHERE value = ?)';
  const res = await (await db(env)).prepare(`SELECT * FROM tj_req INDEXED BY tj_req_stage WHERE ${ACTIVE_SQL} AND ${mineQ}
      UNION ALL SELECT * FROM tj_req INDEXED BY tj_req_stage WHERE ${ENDED_SQL} AND since > ? AND ${mineQ}
      ORDER BY id DESC LIMIT 60`).bind(user, t - 30 * DAY, user).all();
  const rows = (res.results || []).map(rowOf);
  const gate = rows.some(r => r.stage === 'ready') ? await gateInfo(env, await loadCfg(env)) : null;
  const body = JSON.stringify({ items: rows.map(r => view(r, false, gate)) });
  const tag = 'W/"' + md5(body).slice(0, 20) + '"';
  const h = { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store', etag: tag };
  if (request && request.headers.get('if-none-match') === tag) return new Response(null, { status: 304, headers: h });
  return new Response(body, { headers: h });
}

/** 正在传的那一批的实时进度（/app/flow 用）：tj_kv 里缓存 5 秒，好几个人同时看也只问一次；VPS 熔断中不问，用定时任务记下的。
    2.7：问之前先盖个戳（at = 现在，数还是上一份）：问的这几秒里别人来看直接用上一份，不跟着一起去问 VPS；
    最多等 8 秒（以前跟着传输调用的 60 秒，VPS 慢的时候 App 的请求也挂一分钟）；问不成用上一份 */
async function flowLive(env, cfg, b){
  const m = await kvGet(env, 'flow:live');
  const mine = m && m.id === b.id && m.job === b.d.job ? m : null;
  if (mine && now() - mine.at < LIMIT.flowLive) return mine;
  const c = context(env, cfg, 2);
  c.health = await loadHealth(env);
  if (depOpenUntil(c, 'vps') || !env.LINK_KEY) return mine;
  const last = mine || (b.d.live ? { ...b.d.live, id: b.id, job: b.d.job } : null);
  await kvPut(env, 'flow:live', { ...(last || {}), id: b.id, job: b.d.job, at: now() }, MIN).catch(() => {});
  try {
    const s = await tf(c, 'job', { jobid: b.d.job, detail: 1 }, LIMIT.flowLiveMs);
    if (s.missing || s.finished) return last;           // 传完 / 丢了：定时任务下一轮会处理
    const v = { id: b.id, job: b.d.job, at: now(), ...liveOf(s) };
    await kvPut(env, 'flow:live', v, MIN).catch(() => {});
    return v;
  } catch { return last; }
}
/** 请求中心最上面那张卡（2.6）：凑批进度和正在传的那一批，给动画和进度条。
    只有汇总：等着几部、这一批几部、字节 / 速度 / 剩余时间、我的是哪几条（请求编号），不带别人的片名。
    poll = App 多久再问：这一批在传时 5 秒，平时 20 秒。带 ETag（不算 at），没变回 304 */
async function appFlow(env, user, request){
  const d = await db(env);
  const cfg = await loadCfg(env);
  /* 3.1.3（用户要求 2026-12-19「自动化系统传输任务不要广播给所有用户」）：只给和这个人有关的——
     · 批量：只给「里面有他自己的请求」的那一批（自动拉片这类系统自己开的批次、别人的批次都不给）；
       两批同时在传（3.1 收尾接力）时给有他的那一批：在 copy 的优先、同样的挑编号小的，收尾中的取最新的
     · 凑批进度：他自己有等着凑批的才给（以前所有人都看得到「凑批 x / 16」，哪怕等着的全是别人的、自动拉片的） */
  const [gate, mineReady, bx] = await Promise.all([
    gateInfo(env, cfg),
    d.prepare(`SELECT COUNT(*) AS n FROM tj_req WHERE stage = 'ready' AND EXISTS (SELECT 1 FROM json_each(tj_req.users) WHERE value = ?)`).bind(user).first(),
    d.prepare(`SELECT b.* FROM tj_batch b WHERE b.ended = 0 AND EXISTS (SELECT 1 FROM tj_req r WHERE r.bat = b.id AND r.stage NOT IN ('cancelled', 'failed')
        AND EXISTS (SELECT 1 FROM json_each(r.users) WHERE value = ?))
      ORDER BY (b.stage = 'copy') DESC, CASE WHEN b.stage = 'copy' THEN -b.id ELSE b.id END DESC LIMIT 1`).bind(user).first()
  ]);
  gate.mine = (mineReady && mineReady.n) || 0;
  let batch = null;
  if (bx){
    const b = batchOf(bx);
    const mine = ((await d.prepare(`SELECT id FROM tj_req WHERE bat = ? AND stage NOT IN ('cancelled', 'failed')
        AND EXISTS (SELECT 1 FROM json_each(tj_req.users) WHERE value = ?) ORDER BY id`).bind(b.id, user).all()).results || []).map(x => x.id);
    const copying = b.stage === 'copy';
    const live = (copying && b.d.job ? await flowLive(env, cfg, b) : null) || b.d.live || {};
    const shown = batchShown(b, live), total = shown.total;
    /* 2.7：字节数、百分比只往前走（重开以后不往回跳，见 batchShown）；还没有作业号（开作业的回答丢了、910 说在传但没找到作业号）
       就没有速度和剩余时间（App 按速度往前推算进度条，拿上一个作业的速度会一直往前跑） */
    const running = copying && !!b.d.job;
    batch = { id: b.id, stage: copying ? 'copy' : b.stage === 'purge' ? 'purge' : 'verify', items: b.items.length, mine,
              bytes: copying ? shown.bytes : total, total, speed: running ? live.speed || 0 : 0, eta: running ? live.eta ?? null : copying ? null : 0,
              files: { done: copying ? live.done || 0 : (b.d.files || live.files || 0), total: b.d.files || live.files || 0 },
              started: b.d.started || 0, pct: copying ? Math.round(shown.pct * 100) : 100 };
  }
  /* 3.5：凑批的说明是写给控制台看的，碰上外部限制会带网盘名、传输的内部说法：给 App 的换成大概的话 */
  if (gate.why && /PikPak|dropbox|VPS|rclone|WebDAV|Worker|传输先停着/i.test(gate.why)) gate.why = /排队放行|在传/.test(gate.why) ? HINT.queue : HINT.busy;
  const out = { gate: gate.mine ? gate : null, batch, poll: batch && batch.stage === 'copy' ? 5 : 20 };
  const tag = 'W/"' + md5(JSON.stringify(out)).slice(0, 20) + '"';
  const h = { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store', etag: tag };
  if (request && request.headers.get('if-none-match') === tag) return new Response(null, { status: 304, headers: h });
  return new Response(JSON.stringify({ at: now(), ...out }), { headers: h });
}

/* ══════════════════════════════════════════════════════════════════
   控制面板接口
   ══════════════════════════════════════════════════════════════════ */
function safeEq(a, b){
  a = String(a || ''); b = String(b || '');
  if (!a || !b || a.length !== b.length) return false;
  let x = 0;
  for (let i = 0; i < a.length; i++) x |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return x === 0;
}
/** 3.3 备用空间「人工合并完成」（控制台的按钮）：落地了、还没合并的，先看它们还在不在备用的 /auto 里（剧集看剧集区）——
    不在了 = 合并了，记下；还在 = 回给控制台（force 就一起记上）。还在往备用里传的不算（还没到）。remote = 只看这一个备用的 */
/** POST /admin/api/batch { id, act: 'native' | 'webdav' }（3.3.2）：这一批改从 PikPak 原生接口读（或者改回 WebDAV）。
    2026-12-19：WebDAV 网关传大文件只有 0.1–0.2 MB/s（批量 #20 还剩 161 GB 要传 8 天），原生接口 30–45 MB/s。
    停掉正在跑的作业，下一轮按新的来源同一个 key 重开（batchLaunch 带 from + sizeOnly：传完的按大小认，不重传）。
    要人手动切：原生接口量大容易惹 PikPak 风控（人机验证就是这么来的），默认还是 WebDAV */
async function adminBatch(env, body){
  const act = String(body.act || ''), id = parseInt(body.id, 10) || 0;
  if (act !== 'native' && act !== 'webdav') return json({ error: '未知操作（只有 native / webdav）' }, 400);
  const c = context(env, await loadCfg(env), 30);
  const row = await (await db(env)).prepare('SELECT * FROM tj_batch WHERE id = ?').bind(id).first();
  if (!row) return json({ error: '没有这一批' }, 404);
  const b = batchOf(row);
  if (b.ended || b.stage !== 'copy') return json({ error: '这一批不在传输中' }, 409);
  const want = act === 'native' ? 'pikpak' : '';
  if ((b.d.from || '') === want) return json({ ok: 1, batch: b.id, from: want || 'webdav', unchanged: 1 });
  if (want) b.d.from = want; else delete b.d.from;
  const job = b.d.job || 0;
  if (job){ await stopJob(c, job); bBurn(b); }
  b.d.job = 0; b.d.cb = 0; b.d.tryAt = 0;
  delete b.d.cbAt; delete b.d.running; delete b.d.wait;
  await saveBatch(c, b);
  await clog(c, 0, '面板：批量 #' + b.id + ' 改从' + (want ? ' PikPak 原生接口' : ' WebDAV') + '读' +
    (job ? '，停掉作业 ' + job + '，下一轮重开（已经传完的按大小认，不重传）' : '，下一轮按它开'));
  return json({ ok: 1, batch: b.id, from: want || 'webdav', stopped: job });
}

async function adminSpare(env, body){
  if (String(body.act || '') !== 'merged') return json({ error: '未知操作（只有 merged）' }, 400);
  const c = context(env, await loadCfg(env), 30);
  const caps = await tfCaps(c);
  const primary = caps.dsts[0] || 'dropbox:', only = body.remote ? String(body.remote) : '', force = !!body.force;
  const rows = [];
  for (const s of await spareOf(env, primary, true)) if (!only || s.remote === only) for (const x of s.items) if (x.landed) rows.push({ ...x, remote: s.remote });
  const still = [], merged = [];
  const by = new Map();
  for (const x of rows){ if (!by.has(x.remote)) by.set(x.remote, []); by.get(x.remote).push(x); }
  for (const [rm, xs] of by){
    let ex = null;
    if (!force){
      const items = [...new Set(xs.filter(x => !x.sub).map(x => x.item))].slice(0, 200);
      const tv = [...new Set(xs.filter(x => x.sub).map(x => x.item))].slice(0, 200);
      try { const j = await tf(c, 'exists', { items, ...(tv.length ? { tv } : {}), dst: rm }); ex = { m: j.exists || {}, tv: j.tv || {} }; }
      catch (e){ return json({ error: '没核对成 ' + rm + ' 的 /auto 里还有没有（' + String(e.message).slice(0, 120) + '），这次没记', remote: rm }, 502); }
    }
    for (const x of xs){
      /* 只有明确说「不在了」的才算合并了（问漏了的、回包里没有的当还在） */
      const map = ex ? (x.sub ? ex.tv : ex.m) : null;
      const there = map ? map[x.item] !== 0 && map[x.item] !== false : false;
      (there ? still : merged).push(x);
    }
  }
  if (merged.length){
    const d = await db(env), t = now();
    await d.batch(merged.map(x => d.prepare('UPDATE tj_spare SET merged = ? WHERE rid = ?').bind(t, x.id)));
    for (const x of merged) await logMsg(env, x.id, '备用空间：人工合并完成（' + x.remote + (force ? '，没核对 /auto' : '') + '）');
  }
  const left = (await spareOf(env, primary)).filter(s => s.landed);
  return json({ ok: 1, merged: merged.length, still: still.map(x => ({ id: x.id, title: x.title, season: x.season, remote: x.remote, item: x.item })),
                left: left.reduce((a, s) => a + s.landed, 0) });
}
/** 3.4：原地等外部限制的（r.d.wait）→ 原因码（state 的 reqs[].hold） */
/** 3.4.1：在歇着 / 等外面的事（不是卡住，别去推它）：state 的 reqs[].wait */
const WAIT_AS = { pkslow: 'traffic', switch: 'hold', key: 'auth', crawl: 'throttle', pkverify: 'captcha', space: 'space', pkspace: 'space', pktraffic: 'traffic', copyhold: 'hold', hold: 'hold', release: 'traffic', burn: 'burn', auth: 'auth' };
const HOLD_CODE = { pkslow: 'pk_traffic', pktraffic: 'pk_traffic', space: 'dropbox_full', pkspace: 'pk_full', auth: 'auth', key: 'auth' };
/** 3.5 自己还会不会再来：{ at, n, max }（at = 0：不会了）；不是失败的 = null */
const autoOf = (r) => { if (r.stage !== 'failed') return null; const x = nextRev(r); return { at: x.at, n: x.n, max: x.max }; };
/** 要人做什么；不用人 = '' */
const needOf = (r) => r.stage === 'failed' ? (nextRev(r).at ? '' : NEED[revCode(r)] || NEED.other)
  : ENDED.includes(r.stage) ? '' : r.d.wait === 'key' ? r.d.fix || '' : r.d.wait === 'pkverify' ? '用这个 PikPak 账号在 App 或网页上登录一次过验证' : r.d.wait === 'auth' ? '看 Dropbox 的授权' : '';
/** 它这一步要用的依赖在等人改设置（批量成员、等待凑批的自己没有记） */
const depNeed = (r, health) => { for (const k of r.stage === 'ready' ? ['vps'] : STAGE_DEPS[r.stage] || []) if (health[k] && health[k].fix) return health[k].fix; return ''; };
async function adminState(env){
  const d = await db(env);
  const cfg = await loadCfg(env);
  /* 进行中的在前、再是最近结束的，最多 200 条。2.7：分两次取（进行中的走 stage 的索引；最近的 200 条按主键倒着读），
     以前整张表按「结束没有」排一遍序，面板开着每 15 秒读一遍整张 tj_req */
  /* 3.1.1：互不依赖的读一起发（以前十几次一个接一个，控制台的「请求添加」页打开要 4–6 秒） */
  const c = context(env, cfg, 1);
  const [actR, recentR, logsR, tok, queuedR, slots, health, gate, bx, batchesR, tfCapsV, stSubV, tickLast] = await Promise.all([
    d.prepare(`SELECT * FROM tj_req INDEXED BY tj_req_stage WHERE ${ACTIVE_SQL} ORDER BY id DESC LIMIT 200`).all(),
    d.prepare('SELECT * FROM tj_req ORDER BY id DESC LIMIT 200').all(),
    d.prepare('SELECT * FROM tj_log ORDER BY id DESC LIMIT 200').all(),
    kvGet(env, 'pk:tok'),
    d.prepare("SELECT * FROM tj_req WHERE stage = 'queued'").all(),
    loadSlots(c),
    loadHealth(env),
    /* 批量（2.6）：凑批进度、最近一批（在传的优先）、传输 Worker 会什么 */
    gateInfo(env, cfg),
    d.prepare("SELECT * FROM tj_batch ORDER BY (ended = 0) DESC, (stage = 'copy') DESC, CASE WHEN stage = 'copy' THEN -id ELSE id END DESC LIMIT 1").first(),
    d.prepare("SELECT * FROM tj_batch WHERE ended = 0 AND stage = 'copy' ORDER BY id").all(),
    kvGet(env, 'tf:caps'),
    kvGet(env, 'st:sub').catch(() => null),
    kvGet(env, 'tick:last')
  ]);
  const act = actR.results || [];
  const recent = recentR.results || [];
  const byId = new Map();
  for (const x of act.concat(recent)) byId.set(x.id, x);
  const reqs = [...byId.values()].sort((a, b) => (ENDED.includes(a.stage) - ENDED.includes(b.stage)) || b.id - a.id).slice(0, 200)
    .map(x => { const r = rowOf(x); return { ...view(r, true), users: r.users, item: r.d.item || '', cur: r.d.cur ? r.d.cur.t : '', tried: (r.d.tried || []).length,
      tag: r.d.tag || '', home: r.d.home ? (r.d.home.gone ? '找不到了（改了名或删了）' : r.d.home.path) : '', sub: r.d.sub || '', bat: r.bat || 0, bid: r.bid || 0,
      vers: (r.d.vers || []).length, next: r.next || 0, since: r.since || 0, errs: r.d.errs || 0, check: r.d.check || null,
      /* 3.0：code = 失败的原因码（不是失败的为空）；hold = 进行中、卡在账号 / 依赖上原地等的原因码（PikPak 空间满、登录不上…；没卡为空） */
      code: codeOf(r), hold: r.d.wait === 'hold' && ['queued', 'check', 'rename'].includes(r.stage) ? failCode(r.note, r.stage) : !ENDED.includes(r.stage) && HOLD_CODE[r.d.wait] || '', parks: r.d.parks || 0,
      wait: !ENDED.includes(r.stage) && WAIT_AS[r.d.wait] || '', restUntil: !ENDED.includes(r.stage) && r.d.restUntil || 0, burn: r.d.burn || 0,
      auto: autoOf(r), need: needOf(r) || depNeed(r, health) }; })
    .map(x => x.need && !x.wait && x.stage !== 'failed' ? { ...x, wait: 'auth', hold: 'auth' } : x);
  /* 3.4.3：分批放行：排到第几个现算（存的 note 是上一次醒来时的） */
  const rel = await kvGet(env, 'pk:rel').catch(() => null), all3 = act.map(rowOf), cr = { cfg };
  const line = rel && rel.at ? relSort(all3.filter(r => relWaits(r) && !acctMoved(cr, r))) : [], mv = relSort(all3.filter(r => acctMoved(cr, r) && !r.d.batch && r.stage !== 'verify'));
  for (const x of reqs){
    let i = line.findIndex(r => r.id === x.id);
    if (i >= 0){ x.release = { ahead: i, of: line.length, why: rel.why }; x.wait = 'traffic'; x.hold = ''; x.note = relText(rel.why, i); continue; }
    i = mv.findIndex(r => r.id === x.id);
    if (i >= 0){ x.release = { ahead: i, of: mv.length, why: 'repush' }; x.wait = 'traffic'; x.hold = ''; x.note = '换了 PikPak 账号，这一部要重新推' + (i ? '，前面还有 ' + i + ' 部' : ''); }
  }
  const run3 = all3.filter(r => r.stage === 'copy' && (r.d.job || r.d.batch)), fresh3 = rel ? run3.filter(r => relAt(r) >= rel.at) : [];
  const pkRelease = rel && rel.at ? { phase: rel.phase, why: rel.why, at: rel.at, since: rel.since, cap: relCap(rel, cfg, fresh3), waiting: line.length, repush: mv.length,
    running: (rel.phase === 'open' ? run3 : fresh3).length } : null;
  const logs = logsR.results || [];
  /* 排队位置：和定时任务同一套排序（每个人的第一个先上、人多的优先、先来后到） */
  const queued = schedule(queuedR.results || []);
  const pos = new Map(queued.map((r, i) => [r.id, i + 1]));
  for (const r of reqs) if (pos.has(r.id)) r.pos = pos.get(r.id);
  let batch = null;
  if (bx){
    const b = batchOf(bx), live = b.d.live || {}, shown = batchShown(b), running = b.stage === 'copy' && !!b.d.job;
    /* jobless（2.7）：910 说这一批在传、作业号还没接上（面板写「传输中（作业号未知）」，不算出错） */
    batch = { id: b.id, stage: b.stage, items: b.items.length, job: b.d.job || 0, why: b.d.why || '', err: b.d.err || '', off: b.d.off || '',
              bytes: shown.bytes, total: shown.total, speed: running ? live.speed || 0 : 0,
              eta: running ? live.eta ?? null : null, started: b.d.started || 0, ended: b.ended || 0, pct: Math.round(shown.pct * 100),
              jobless: b.stage === 'copy' && !b.d.job && b.d.running ? 1 : 0 };
    if (b.stage === 'copy' && !b.ended) slots.batch = b.id;
  }
  /* 3.1：在 copy 的全部批量（接力时可能两批），各自的 transfers（xf）、进度、速度、剩余时间、文件数；batch 照旧是上面那一批 */
  const t3 = now(), cx = { cfg, memo: {} };
  const batches = (batchesR.results || []).map(batchOf).map(b => {
    const live = b.d.live || {}, shown = batchShown(b), running = !!b.d.job;
    return { id: b.id, items: b.items.length, job: b.d.job || 0, xf: xfOf(cx, b), inflight: holdsVps(b) ? inflight(cx, b, t3) : 0,
             pct: Math.round(shown.pct * 100), bytes: shown.bytes, total: shown.total, speed: running ? live.speed || 0 : 0,
             eta: running ? live.eta ?? null : null, files: Number(live.files) || b.d.files || 0, done: Number(live.done) || 0,
             fresh: liveFresh(b, t3) ? 1 : 0, started: b.d.started || 0, wait: b.d.wait || '', dst: b.d.dst || '',
             from: b.d.from === 'pikpak' ? 'pikpak' : 'webdav' };
  });
  slots.budget = { B: budgetOf(cfg), used: (slots.vpsCost || 0) + batches.reduce((a, x) => a + x.inflight, 0) };
  slots.budget.free = Math.max(0, slots.budget.B - slots.budget.used);
  /* 2.8：片库认不认剧集区（st:sub）一起算进去：面板上写清楚剧集放哪儿、为什么 */
  const caps = capsOf(cfg, tfCapsV, stSubV);
  /* 3.2：各 Dropbox 目标剩多少（tf:space）、已经分到它还没落地的（3.3：定了目标的 + 按组的目标算的没定的）；
     spaceFull = 上一轮因为都装不下没开批 / 没传（控制台看这个）；3.3 spare = 用了备用空间、还没点「合并完成」的（控制台据此提醒） */
  let space = [];
  const fulls = (await kvGet(env, 'sp:full').catch(() => null)) || {};
  if (caps.dst && caps.dsts.length){
    const sp = await kvGet(env, 'tf:space').catch(() => null);
    const list = (sp && Array.isArray(sp.list)) ? sp.list : [];
    const sm = list.length ? await buildModel(env, caps.dsts, list).catch(() => null) : null;
    space = caps.dsts.map((rm, i) => { const x = list.find(y => y.remote === rm) || {};
      return { remote: rm, primary: i === 0 ? 1 : 0, ok: x.ok === undefined ? null : x.ok, free: Number.isFinite(freeOf(x)) ? freeOf(x) : null, total: x.total || null,
               used: x.total ? x.used ?? null : null, known: Number.isFinite(freeOf(x)) ? 1 : 0, at: (sp && sp.at) || 0,
               full: fulls[rm] ? { since: fulls[rm].since, until: fulls[rm].until, n: fulls[rm].n } : null,      // 3.4
               assigned: sm ? (sm.pinnedOn[rm] || 0) + (sm.looseOn[rm] || 0) : 0 }; });
  }
  const spare = await spareOf(env, (caps.dsts && caps.dsts[0]) || 'dropbox:').catch(() => []);
  /* 3.3.1：最近 3 小时里 PikPak 要过人机验证（还没有原生接口下载成功过） */
  const pkv = await kvGet(env, 'pk:verify').catch(() => null);
  const pkVerify = pkv && pkv.at && now() - pkv.at < 3 * HOUR ? pkv : null;
  /* 3.4 */
  const [trf, quota, pkSp] = await Promise.all(['pk:traffic', 'pk:quota', 'pk:space'].map(k => kvGet(env, k).catch(() => null)));
  let pkTrf = null;
  if (trf && trf.at && !trf.off){
    const w = await d.prepare(`SELECT COUNT(*) AS n FROM tj_req WHERE ${ACTIVE_SQL} AND json_valid(data) AND json_extract(data, '$.wait') = 'pktraffic'`).first();
    pkTrf = { used: trf.used || 0, limit: trf.limit || 0, since: trf.since, at: trf.at, probeAt: trf.probeAt || 0, nextAt: trf.nextAt || 0, resetAt: trf.resetAt || 0,
              src: trf.src || '', webdav: trf.web ? 0 : 1, mode: cfg.overTraffic, waiting: (w && w.n) || 0, text: trafficText(trf), err: String(trf.err || '').slice(0, 600) };
  }
  /* 3.5.2 */
  const sl = await kvGet(env, 'pk:slow').catch(() => null);
  let pkSlow = null;
  if (sl && (sl.webdav || sl.native)){
    const both = sl.webdav && sl.native, w = both ? await d.prepare(`SELECT COUNT(*) AS n FROM tj_req WHERE ${ACTIVE_SQL} AND json_valid(data) AND json_extract(data, '$.wait') = 'pkslow'`).first() : null;
    pkSlow = { src: both ? 'all' : sl.webdav ? 'webdav' : 'native', since: Math.min(...[sl.webdav, sl.native].filter(Boolean).map(x => x.since)), until: sl.until, why: sl.why || '',
               probeAt: sl.probeAt || 0, nextAt: sl.native ? sl.nextAt || 0 : 0, waiting: (w && w.n) || 0 };
  }
  const pkQuotaOut = quota && quota.at ? { src: quota.src, used: quota.used || 0, limit: quota.limit || 0, at: quota.at, resetAt: quota.resetAt || 0, expireAt: quota.expireAt || 0,
    perDay: quota.perDay || 0, fullAt: quota.fullAt || 0, offline: quota.offline || null, upload: quota.upload || null, err: quota.err || '', raw: quota.raw || '' } : null;
  const pkSpaceOut = pkSp && pkSp.limit ? { limit: pkSp.limit, usage: pkSp.usage, free: Math.max(0, pkSp.limit - pkSp.usage), at: pkSp.at } : null;
  const spaceFull = tickLast && tickLast.dstFull && now() - (Number(tickLast.at) || 0) < LIMIT.gateFresh ? tickLast.dstFull
    : (act.map(rowOf).find(r => r.d.wait === 'space') || {}).note || '';      // 3.4：在等空间的那几条睡着时也一直看得到
  return { ver: VER, forceAdd: 1, now: now(), health, slots, tick: tickLast, queued: queued.length, gate, batch, batches, caps, space, spaceFull, spare, pkVerify,
    pkTraffic: pkTrf, pkSlow, pkRelease, pkQuota: pkQuotaOut, pkSpace: pkSpaceOut, pausedUntil: cfg.paused && cfg.pausedUntil || 0,
    cfg: { pkUser: mask(cfg.pkUser), pkSet: !!(cfg.pkUser && cfg.pkPass), tpl: cfg.tpl, lang: cfg.lang, grp: cfg.grp,
           userCap: cfg.userCap, globalCap: cfg.globalCap, paused: !!cfg.paused, pausedUntil: cfg.paused && cfg.pausedUntil || 0, overTraffic: cfg.overTraffic, copyHold: cfg.copyHold || null, pkToken: tok ? { exp: tok.exp } : null,
           pkSlots: cfg.pkSlots, vpsSlots: cfg.vpsSlots, autoReady: cfg.autoReady !== false, tagNames: cfg.tagNames !== false,
           batch: cfg.batch !== false, smart: cfg.smart !== false, batchMin: cfg.batchMin, batchMax: cfg.batchMax, batchWait: cfg.batchWait, xfers: cfg.xfers,
           checkers: cfg.checkers, basketMax: cfg.basketMax, tvSub: cfg.tvSub || '' },
    env: { LB_GATE: !!env.LB_GATE, LINK_KEY: !!env.LINK_KEY, LB_BASE: base(env, 'LB_BASE', 'https://lb.cuven.us'),
           TRANSFER_BASE: base(env, 'TRANSFER_BASE', 'https://transfer.cuven.us'), AUTO_DIR: String(env.AUTO_DIR || 'auto'),
           STREAM_BASE: base(env, 'STREAM_BASE', 'https://stream.cuven.online') },
    reqs, logs };
}
/** POST /admin/api/req：单条 { id, act }（回包和 2.9 一样）；3.0 起也收批量 { ids: [..], act }，每条照单条的规则做，
    回 { ok: 做成了几条, n: 一共几条, results: [{ id, status, ok, error?, request? }] }（一次最多 100 条，一条一条做，重复的只做一次） */
async function adminReq(env, body){
  if (Array.isArray(body.ids)){
    const ids = [...new Set(body.ids.map(x => parseInt(x, 10)).filter(x => x > 0))];
    if (!ids.length) return json({ error: 'ids 是空的' }, 400);
    if (ids.length > LIMIT.reqBatch) return json({ error: '一次最多 ' + LIMIT.reqBatch + ' 条' }, 400);
    const cfg = await loadCfg(env);
    const results = [];
    for (const id of ids){
      let status, j;
      try { [status, j] = await adminReqOne(env, cfg, id, String(body.act || '')); }
      catch (e){ status = 500; j = { error: (e && e.message) || String(e) }; }
      results.push({ id, status, ok: status === 200 && j.ok ? 1 : 0, ...(j.error ? { error: j.error } : {}), ...(j.request ? { request: j.request } : {}) });
    }
    return json({ ok: results.filter(x => x.ok).length, n: results.length, results });
  }
  const [status, j] = await adminReqOne(env, await loadCfg(env), parseInt(body.id, 10) || 0, String(body.act || ''));
  return json(j, status);
}
/** 从出事的那一步重来（面板 / 控制台的重试、3.4 自己放回去的共用）：推送之前的从头来，试过的规格清零 */
function rewind(r, cfg){
  let from = ENDED.includes(r.stage) ? (r.d.lastStage || 'queued') : r.stage;
  /* 等待凑批时取消的（2.6）：取消时 PikPak 那份已经删了，从推送那一步重来（同一个规格可以再推） */
  if (r.stage === 'cancelled' && from === 'ready' && cfg.pkUser){ forget(r); from = 'queued'; }
  if (from === 'queued'){ r.d.tried = []; delete r.d.versAt; }
  /* 批量传输里出的事（2.6）：离开那一批；还没传完的回去等凑批（关了批量就直接单个传） */
  if (r.bat || r.d.batch){
    if (from === 'copy' && r.d.batch) from = cfg.batch === false ? 'copy' : 'ready';
    delete r.d.batch; r.bat = 0;
  }
  r.d.errs = 0; r.d.ctries = 0; r.d.rtries = 0; r.d.job = 0;
  /* 3.0：重试 = 人 / 控制台看过了，自愈的次数、原因码从头算 */
  for (const k of ['errSince', 'code', 'parks', 'miss', 'missDrops', 'lost', 'mm', 'restUntil', 'crawl', 'ext', 'burn', 'burnN', 'wait', 'again']) delete r.d[k];
  delete r.d.fix; delete r.d.keyN;
  r.stage = from; r.next = now(); r.since = now();
}
/** 同一部 / 同一季别的在进行中的那一条 */
const liveOther = async (env, r) => (await db(env)).prepare(`SELECT id FROM tj_req WHERE src = ? AND tmdb = ? AND season = ? AND id != ? AND ${ACTIVE_SQL}`)
  .bind(r.src, r.tmdb, r.season, r.id).first();
async function adminReqOne(env, cfg, id, act){
  const r = await getReq(env, id);
  if (!r) return [404, { error: '没有这条请求' }];
  const c = context(env, cfg, 20);
  if (act === 'delete'){
    await (await db(env)).prepare('DELETE FROM tj_req WHERE id = ?').bind(r.id).run();
    await logMsg(env, r.id, '面板：删除');
    return [200, { ok: 1 }];
  }
  if (act === 'cancel'){
    if (ENDED.includes(r.stage)) return [400, { error: '已经结束了' }];
    r.d.lastStage = r.stage;
    /* 等待凑批的（2.6）也还只在 PikPak 上：一起删 */
    if (['download', 'clean', 'check', 'ready'].includes(r.stage) && cfg.pkUser){
      if (r.d.task) await pkDelTasks(c, [r.d.task], true).catch(() => {});
      if (r.d.file) await pkTrash(c, [r.d.file]).catch(() => {});
      if (r.d.junk) await pkTrash(c, [r.d.junk]).catch(() => {});       // 清洗挑剩的原文件夹（2.7）
    }
    /* 批量传输里的（2.6）：拿不出那个作业，这一批照常跑完；传完这一条不核对、不删（batchDone 再写一句） */
    if (r.stage === 'copy' && r.d.batch)
      await logMsg(env, r.id, '面板：取消。批量 #' + r.d.batch + ' 正在传，这一批照常跑完；这一条传完不核对、不删，它传到 Dropbox 的那份会留在原处');
    /* since = 取消的时刻（2.7：/app/requests 按 since 取 30 天内结束的，和 done / failed 一样） */
    r.stage = 'cancelled'; r.next = 0; r.note = '已取消'; r.since = now();
  } else if (act === 'retry'){
    /* 失败 / 取消的：从出事的那一步重来（推送之前的就从头来，试过的规格清零） */
    if (r.stage === 'done') return [400, { error: '已经发行了' }];
    const live = await liveOther(env, r);
    if (live) return [409, { error: '同一部 / 同一季已经有一条在进行中（#' + live.id + '）' }];
    rewind(r, cfg);
    for (const k of ['rev', 'revc', 'revAt', 'revEnd', 'gone']) delete r.d[k];                                  // 3.4
    r.note = '面板：重试';
  } else if (act === 'reset'){
    /* 3.4.1：整个从头来：试过的规格清零、旧文件丢掉（进回收站）、申请人和编号留着 */
    if (r.stage === 'done') return [400, { error: '已经发行了' }];
    if (r.stage === 'copy' && r.d.batch) return [409, { error: '在批量 #' + r.d.batch + ' 里传着，等它传完再来' }];
    if (await liveOther(env, r)) return [409, { error: '同一部 / 同一季已经有一条在进行中' }];
    if (r.d.job) await stopJob(c, r.d.job);
    if (cfg.pkUser){
      if (r.d.task) await pkDelTasks(c, [r.d.task], true).catch(() => {});
      for (const id of [r.d.file, r.d.junk]) if (id) await pkTrash(c, [id]).catch(() => {});
    }
    rewind(r, cfg);
    forget(r);
    const keep = {};
    for (const k of ['dup', 'want', 'dst', 'dstAt', 'drops']) if (r.d[k] !== undefined) keep[k] = r.d[k];
    r.d = { ...keep, tried: [] };
    r.stage = 'queued'; r.pct = 0; r.note = '从头来：重新排队';
  } else if (act === 'skip'){
    if (!['download', 'clean', 'check', 'queued', 'ready'].includes(r.stage)) return [400, { error: '只有推送 / 下载 / 清洗 / 等待凑批阶段能换规格' }];
    if (!cfg.pkUser) return [400, { error: '先填 PikPak 账号' }];
    await drop(c, r, '面板：换下一个规格');
  } else if (act === 'now'){
    r.next = 0;
    delete r.d.restUntil;                              // 3.3.11：限速歇着的，提前叫醒
    if (r.d.wait === 'burn') delete r.d.burn;          // 3.4.1：人看过了，重新数
  } else return [400, { error: '未知操作' }];
  if (r.stage === 'failed' || r.stage === 'cancelled') r.d.lastStage = r.d.lastStage || 'queued';
  const ok = await saveReq(env, r);
  await logMsg(env, r.id, '面板：' + act);
  return [200, { ok: ok ? 1 : 0, request: view(r, true) }];
}
/** GET /admin/api/failed?days=14（3.0）：这几天里失败的全部（不只最近 200 条，最多 1000 条），控制台的「失败处理」用。
    每条带原因码、原因、在哪一步失败的、试过 / 一共几个规格、最后 5 条日志 */
async function adminFailed(env, Q){
  const d = await db(env);
  const days = clamp(parseInt(Q.get('days') || '', 10) || LIMIT.failedDays, 1, 90);
  const rows = ((await d.prepare("SELECT * FROM tj_req INDEXED BY tj_req_stage WHERE stage = 'failed' AND since >= ? ORDER BY since DESC LIMIT ?")
    .bind(now() - days * DAY, LIMIT.failedMax).all()).results || []).map(rowOf);
  const logs = new Map();
  if (rows.length){
    const ls = (await d.prepare(`SELECT rid, at, msg FROM (SELECT rid, at, msg, ROW_NUMBER() OVER (PARTITION BY rid ORDER BY id DESC) AS n
        FROM tj_log WHERE rid IN (SELECT value FROM json_each(?))) WHERE n <= 5 ORDER BY rid, at DESC`).bind(JSON.stringify(rows.map(r => r.id))).all()).results || [];
    for (const l of ls){ if (!logs.has(l.rid)) logs.set(l.rid, []); logs.get(l.rid).push({ at: l.at, msg: l.msg }); }
  }
  const items = rows.map(r => ({ id: r.id, src: r.src, tmdb: r.tmdb, season: r.season || 0, title: r.title || '', year: r.year || '',
    code: codeOf(r), note: r.note || '', lastStage: r.d.lastStage || 'queued', failedAt: r.since || 0, created: r.created || 0,
    users: r.users.length, tried: (r.d.tried || []).length, vers: (r.d.vers || []).length, versAt: r.d.versAt || 0,
    cur: r.d.cur ? r.d.cur.t : '', sub: r.d.sub || '', errs: r.d.errs || 0, parks: r.d.parks || 0, auto: autoOf(r), need: needOf(r), logs: logs.get(r.id) || [] }));
  const by = {};
  for (const x of items) by[x.code] = (by[x.code] || 0) + 1;
  return { ver: VER, now: now(), days, n: items.length, by, items };
}
async function adminPk(env){
  const cfg = await loadCfg(env);
  const c = context(env, cfg, 16);
  const out = { set: !!(cfg.pkUser && cfg.pkPass), user: mask(cfg.pkUser) };
  try {
    const a = await pkCall(c, 'GET', '/drive/v1/about');
    const q = (a && a.quota) || {};
    out.ok = 1; out.limit = Number(q.limit) || 0; out.usage = Number(q.usage) || 0;
    try {
      const auto = await autoFolder(c, true);
      const f = await pkFile(c, auto);
      out.auto = f ? { id: auto, name: f.name, same: 1 } : { id: auto, same: 0, hint: '影片库给的 /auto 在这个账号里找不到：两边配的不是同一个 PikPak 账号' };
    } catch (e){ out.auto = { err: e.message }; }
  } catch (e){ out.ok = 0; out.err = e.message; out.captcha = e.captcha ? 1 : 0; }
  return json(out);
}
async function adminLinks(env){
  /* 2.8：用这边配的 tvSub（面板上说片库认不认这个剧集区）；问到片库的同时记下它说的（streamSync → st:sub） */
  const cfg = await loadCfg(env).catch(() => CFG_DEF);
  const c = context(env, cfg, 6);
  const out = {};
  try { const s = await lb(c, '/api/pikpak?do=status'); out.lb = { ok: 1, pikpak: s.on ? (s.ok ? '已登录 ' + (s.user || '') : '登录失败：' + (s.err || '')) : '没配 PikPak' }; }
  catch (e){ out.lb = { ok: 0, err: e.message }; }
  try {
    const p = await tf(c, 'ping', {});
    const caps = Array.isArray(p.caps) ? p.caps.map(String) : [];
    out.transfer = { ok: 1, rclone: p.version || '', core: p.core || '', caps, tv: p.tv || '' };
    /* 顺手记下它会什么（2.6：sub / batch），定时任务就不用再问 */
    const old = await kvGet(env, 'tf:caps').catch(() => null);
    await kvPut(env, 'tf:caps', { caps, tv: String(p.tv || ''), core: String(p.core || ''), at: now(), nofilter: (old && old.nofilter) || 0,
                                  dsts: Array.isArray(p.dsts) ? p.dsts.map(String).slice(0, 20) : [] }).catch(() => {});
  } catch (e){ out.transfer = { ok: 0, err: e.message }; }
  /* tvSub = 片库说它读的剧集区（2.8；没有 = 口令不对、没问成），want = 这边配的：两个一样剧集才放 /auto/<want> */
  try {
    const s = await streamSync(c, [], false);
    out.stream = { ...(s.off ? { ok: 1, off: 1, why: s.why } : { ok: 1, root: s.root }), want: cfg.tvSub || '',
                   ...(typeof s.tvSub === 'string' ? { tvSub: s.tvSub, tvWhy: s.tvWhy || '' } : {}) };
  }
  catch (e){ out.stream = { ok: 0, err: e.message, want: cfg.tvSub || '' }; }
  return json(out);
}

/* ══════════════════════════════════════════════════════════════════
   路由
   ══════════════════════════════════════════════════════════════════ */
export default {
  async scheduled(event, env, ctx){
    ctx.waitUntil(tick(env).catch(e => console.error('tick 失败：', e && e.message)));
  },

  async fetch(request, env, ctx){
    const url = new URL(request.url), p = url.pathname, Q = url.searchParams;
    try {
      if (p === '/' || p === '/index.html')
        return new Response(PANEL, { headers: { 'content-type': 'text/html; charset=utf-8', 'cache-control': 'no-store',
          'x-content-type-options': 'nosniff', 'referrer-policy': 'no-referrer', 'x-frame-options': 'DENY' } });
      if (p === '/version') return json({ ver: VER });

      if (p.startsWith('/app/')){
        if (p === '/app/catalog' && request.method === 'GET') return await appCatalog(env, Q);
        if (p === '/app/detail' && request.method === 'GET') return await appDetail(env, Q);
        /* 2.8：App「全部影片」一次拿齐每一年的电影 / 剧集第一页 */
        if (p === '/app/years' && request.method === 'GET') return await appYears(env, Q, request, ctx);
        /* App 把用户名按 encodeURIComponent 编码后放进头里（头里只能放 ASCII） */
        const appUser = () => { let u = String(request.headers.get('x-cuven-user') || '').trim(); try { u = decodeURIComponent(u); } catch {} return u; };
        /* 2.6：请求中心按「确认」一次提交整个请求篮 */
        if (p === '/app/requests/batch' && request.method === 'POST'){
          const user = appUser();
          if (!user) return json({ error: '要登录' }, 401);
          if (!(await userOK(env, user))) return json({ error: '账户核对不上，重新登录再试' }, 401);
          const body = await request.json().catch(() => null);
          if (!body) return json({ error: '正文是 { items: [{ src, id, season }] }' }, 400);
          return await createBatch(env, user, body);
        }
        /* 2.6：凑批进度和正在传的那一批 */
        if (p === '/app/flow' && request.method === 'GET'){
          const user = appUser();
          if (!user) return json({ error: '要登录' }, 401);
          return await appFlow(env, user, request);
        }
        if (p === '/app/requests'){
          const user = appUser();
          if (!user) return json({ error: '要登录' }, 401);
          if (request.method === 'GET') return await appRequests(env, user, request);
          if (request.method === 'POST'){
            if (!(await userOK(env, user))) return json({ error: '账户核对不上，重新登录再试' }, 401);
            const body = await request.json().catch(() => null);
            if (!body) return json({ error: '正文是 { src, id, season }' }, 400);
            return await createReq(env, user, body, false);
          }
        }
        return json({ error: 'not found' }, 404);
      }

      if (p.startsWith('/admin/api/')){
        if (!env.ADMIN_KEY) return json({ error: '还没配 ADMIN_KEY（Worker 设置 → 变量和机密，类型选「密钥」）' }, 500);
        if (!safeEq(request.headers.get('x-admin-key'), env.ADMIN_KEY)){ await sleep(400); return json({ error: '口令不对' }, 401); }
        const body = request.method === 'POST' ? (await request.json().catch(() => ({}))) : {};
        const op = p.slice('/admin/api/'.length);
        if (op === 'state') return json(await adminState(env));
        if (op === 'cfg'){ await saveCfg(env, body || {}); return json(await adminState(env)); }
        if (op === 'pk') return await adminPk(env);
        if (op === 'links') return await adminLinks(env);
        if (op === 'req') return await adminReq(env, body || {});
        if (op === 'add') return await createReq(env, 'admin', body || {}, true);
        if (op === 'tick') return json(await tick(env, { force: true }));
        if (op === 'failed') return json(await adminFailed(env, Q));
        if (op === 'spare') return await adminSpare(env, body || {});
        if (op === 'batch') return await adminBatch(env, body || {});
        if (op === 'log'){
          const rid = parseInt(Q.get('id') || '0', 10) || 0;
          const rows = (await (await db(env)).prepare('SELECT * FROM tj_log WHERE rid = ? ORDER BY id DESC LIMIT 200').bind(rid).all()).results || [];
          return json({ items: rows });
        }
        return json({ error: 'not found' }, 404);
      }
      return new Response('Not found', { status: 404 });
    } catch (e){
      return json({ error: (e && e.message) || String(e) }, (e && e.status) || (e && e.conf ? 500 : 500));
    }
  },
};

/* ══════════════════════════════════════════════════════════════════
   控制面板
   ══════════════════════════════════════════════════════════════════ */
const PANEL = `<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<title>Cuven 请求添加</title>
<style>
:root{--bg:#0b0c0f;--card:#15171c;--line:#262a33;--text:#e9ebf0;--dim:#8b91a0;--accent:#30d158;--warn:#ff9f0a;--bad:#ff453a;--blue:#0a84ff}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--text);font:14px/1.5 -apple-system,BlinkMacSystemFont,"PingFang SC","Segoe UI",sans-serif}
header{display:flex;align-items:center;gap:12px;padding:16px 20px;border-bottom:1px solid var(--line);position:sticky;top:0;background:rgba(11,12,15,.9);backdrop-filter:blur(12px);z-index:2}
h1{font-size:17px;margin:0}h2{font-size:15px;margin:0 0 12px}.ver{color:var(--dim);font-size:12px}
main{max-width:1180px;margin:0 auto;padding:20px;display:grid;gap:16px}
.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(300px,1fr));gap:16px}
.card{background:var(--card);border:1px solid var(--line);border-radius:14px;padding:16px}
label{display:block;color:var(--dim);font-size:12px;margin:10px 0 4px}
input,select{width:100%;background:#0f1115;border:1px solid var(--line);color:var(--text);border-radius:9px;padding:8px 10px;font:inherit}
button{background:#232731;color:var(--text);border:1px solid var(--line);border-radius:9px;padding:7px 12px;font:inherit;cursor:pointer}
button:hover{border-color:#3a404c}button.pri{background:var(--accent);color:#04210d;border-color:transparent;font-weight:600}
button.small{padding:3px 8px;font-size:12px}.row{display:flex;gap:8px;flex-wrap:wrap;align-items:center}
.ok{color:var(--accent)}.bad{color:var(--bad)}.warn{color:var(--warn)}.dim{color:var(--dim)}
table{width:100%;border-collapse:collapse}th,td{text-align:left;padding:9px 8px;border-bottom:1px solid var(--line);vertical-align:top}
th{color:var(--dim);font-weight:500;font-size:12px}td .t{font-weight:600}.mono{font-family:ui-monospace,Menlo,monospace;font-size:12px}
.bar{display:flex;gap:3px;margin:4px 0 2px}.bar i{flex:1;height:6px;border-radius:3px;background:#2a2f39}.bar i.on{background:var(--accent)}
.bar i.cur{background:linear-gradient(90deg,var(--accent) var(--p),#2a2f39 var(--p))}
.pill{display:inline-block;padding:1px 8px;border-radius:99px;font-size:12px;background:#232731}
.pill.active{background:#0d3a1d;color:var(--accent)}.pill.failed{background:#3b1210;color:var(--bad)}.pill.done{background:#10263f;color:#64b5ff}
.log{max-height:360px;overflow:auto}.log div{padding:3px 0;border-bottom:1px dashed #1f232b}
#login{max-width:360px;margin:12vh auto}.hide{display:none!important}
/* 3.4.4 手机：安全区、点得准、不放大、列表改成卡片 */
header{padding:calc(12px + env(safe-area-inset-top)) calc(20px + env(safe-area-inset-right)) 12px calc(20px + env(safe-area-inset-left))}
main{grid-template-columns:minmax(0,1fr);padding:20px calc(20px + env(safe-area-inset-right)) calc(20px + env(safe-area-inset-bottom)) calc(20px + env(safe-area-inset-left))}
.grid{grid-template-columns:repeat(auto-fit,minmax(min(300px,100%),1fr))}
.card{overflow-wrap:anywhere}header button,h1{white-space:nowrap}.acts{white-space:nowrap}
@media (pointer:coarse),(max-width:720px),(max-height:500px){
 button,button.small{min-height:44px;min-width:44px;font-size:15px;padding:8px 14px}
 input,select{min-height:44px;font-size:16px}
 input[type=checkbox]{width:22px!important;min-height:22px;height:22px;flex:none;margin:0}
 label.row{min-height:44px;flex-wrap:nowrap;font-size:14px}
}
@media (max-width:720px){
 header{position:static;flex-wrap:wrap;gap:8px;padding-left:calc(12px + env(safe-area-inset-left));padding-right:calc(12px + env(safe-area-inset-right))}
 main{padding:12px calc(12px + env(safe-area-inset-right)) calc(20px + env(safe-area-inset-bottom)) calc(12px + env(safe-area-inset-left));gap:12px}
 .card{padding:14px}#login{margin:8vh calc(16px + env(safe-area-inset-right)) 0 calc(16px + env(safe-area-inset-left))}
}
@media (max-width:900px){
 #list table,#list tbody,#list tr,#list td{display:block;width:auto;min-width:0!important;max-width:none!important}#list thead{display:none}
 #list tr{padding:12px 0;border-bottom:1px solid var(--line)}#list tr:last-child{border-bottom:0}#list td{padding:3px 0;border:0}
 .acts{display:flex;flex-wrap:wrap;gap:8px;padding-top:8px!important}
}
@media (max-height:500px){header{position:static}}
</style></head><body>
<div id="login" class="card"><h2>Cuven 请求添加 · 控制面板</h2><label>口令（ADMIN_KEY）</label><input id="key" type="password" autocomplete="current-password">
<div class="row" style="margin-top:12px"><button class="pri" id="enter">进入</button><span id="lerr" class="bad"></span></div></div>
<div id="app" class="hide">
<header><h1>请求添加</h1><span class="ver" id="ver"></span><span style="flex:1"></span>
<button id="tick">立即跑一轮</button><button id="refresh">刷新</button><button id="logout">退出</button></header>
<main>
<div class="card"><h2>系统</h2><div id="sys" class="dim">—</div></div>
<div class="grid">
 <div class="card"><h2>PikPak（清洗用）</h2>
  <div id="pkline" class="dim">—</div>
  <label>账号（邮箱 / 手机号）</label><input id="pkUser" autocomplete="off" placeholder="不改就留空">
  <label>密码</label><input id="pkPass" type="password" autocomplete="new-password" placeholder="不改就留空">
  <div class="row" style="margin-top:12px"><button class="pri" id="savePk">保存</button><button id="testPk">测试登录</button><span id="pkres"></span></div>
  <p class="dim" style="font-size:12px;margin:10px 0 0">必须和影片库 Worker 的 PIKPAK_USER 是同一个账号。密码用 ADMIN_KEY 派生的密钥加密后存进 D1。</p>
 </div>
 <div class="card"><h2>连接</h2><div id="links" class="dim">—</div><div class="row" style="margin-top:12px"><button id="testLinks">测试影片库 / 传输</button></div>
  <h2 style="margin-top:18px">剧集命名</h2>
  <div class="row"><select id="tpl" style="flex:1"><option value="rel">发行名（rel）</option><option value="std">标准（std）</option><option value="season">季目录（season）</option><option value="nest">嵌套（nest）</option><option value="dot">点分（dot）</option></select>
  <select id="lang" style="flex:1"><option value="en">英文名</option><option value="cn">中文名</option><option value="cnen">中英</option></select></div>
  <label>发行组</label><input id="grp">
 </div>
 <div class="card"><h2>限额</h2>
  <label>每个用户同时进行中</label><input id="userCap" type="number" min="1" max="100">
  <label>全部同时进行中</label><input id="globalCap" type="number" min="1" max="1000">
  <label>PikPak 同时云下载</label><input id="pkSlots" type="number" min="1" max="20">
  <label>VPS 同时传输（单个传输；太多会把 rclone 内存吃满）</label><input id="vpsSlots" type="number" min="1" max="8">
  <label class="row" style="margin-top:12px;color:var(--text)"><input id="batch" type="checkbox" style="width:auto"> 批量传输：清洗好的凑够一批一起传（关了就一部一部传）</label>
  <div class="row"><div style="flex:1"><label>凑够几部开一批</label><input id="batchMin" type="number" min="1" max="16"></div>
   <div style="flex:1"><label>一批最多几部</label><input id="batchMax" type="number" min="1" max="16"></div>
   <div style="flex:1"><label>最多等（分钟）</label><input id="batchWait" type="number" min="1" max="1440"></div></div>
  <label class="row" style="margin-top:8px;color:var(--text)"><input id="smart" type="checkbox" style="width:auto"> 智能凑批：所有人加起来凑不满一批时，按这会儿能凑到的几部开（不等赶不上的；最多等的分钟照旧。关了就是固定凑够上面的数）</label>
  <div class="row"><div style="flex:1"><label>并行传输（Transfers）</label><input id="xfers" type="number" min="1" max="16"></div>
   <div style="flex:1"><label>并发核对（Checkers）</label><input id="checkers" type="number" min="1" max="16"></div>
   <div style="flex:1"><label>请求中心一次最多</label><input id="basketMax" type="number" min="1" max="50"></div></div>
  <label>剧集放在 /auto 下面哪个文件夹（PikPak 和 Dropbox 一样，空 = 直接放 /auto；要和传输 Worker 的 AUTO_TV_DIR 一致）</label><input id="tvSub" placeholder="ram2">
  <label class="row" style="margin-top:12px;color:var(--text)"><input id="autoReady" type="checkbox" style="width:auto"> 文件抵达 /auto 自动通过最终审核（不等工作人员发行）</label>
  <label class="row" style="margin-top:8px;color:var(--text)"><input id="tagNames" type="checkbox" style="width:auto"> 名字里带追踪码 [auto-m550-r13]（挪走以后也能一直追踪）</label>
  <label class="row" style="margin-top:8px;color:var(--text)"><input id="paused" type="checkbox" style="width:auto"> 暂停定时任务</label>
  <div class="row" style="margin-top:12px"><button class="pri" id="saveCfg">保存设置</button><span id="cfgres"></span></div>
  <h2 style="margin-top:18px">手动添加</h2>
  <div class="row"><select id="addSrc" style="width:90px"><option value="movie">电影</option><option value="tv">剧集</option></select>
  <input id="addId" inputmode="numeric" placeholder="TMDB 编号" style="flex:1 1 120px"><input id="addSeason" placeholder="季" style="width:60px"><button id="add">添加</button></div><div id="addres" class="dim"></div>
 </div>
</div>
<div class="card" id="list"><h2>请求</h2><table><thead><tr><th>影片</th><th>进度</th><th>规格 / 名字</th><th>用户</th><th></th></tr></thead><tbody id="reqs"></tbody></table></div>
<div class="card"><h2>日志</h2><div id="log" class="log mono"></div></div>
</main></div>
<script>
var KEY='';try{KEY=localStorage.getItem('tjkey')||''}catch(e){}
var $=function(id){return document.getElementById(id)};
/* 3.4.4：改了还没保存的设置：自动刷新不去动它 */
var DIRTY=false,FORM=['tpl','lang','grp','userCap','globalCap','pkSlots','vpsSlots','batch','smart','batchMin','batchMax','batchWait','xfers','checkers','basketMax','tvSub','autoReady','tagNames','paused'];
function touched(e){if(FORM.indexOf(e.target.id)>=0){DIRTY=true;$('cfgres').innerHTML='<span class="warn">改了还没保存</span>'}}
document.addEventListener('input',touched);document.addEventListener('change',touched);
function esc(s){return String(s==null?'':s).replace(/[&<>"']/g,function(c){return{'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]})}
function ago(t){if(!t)return'';var s=Math.round((Date.now()-t)/1000);if(s<60)return s+' 秒前';if(s<3600)return Math.round(s/60)+' 分钟前';if(s<86400)return Math.round(s/3600)+' 小时前';return Math.round(s/86400)+' 天前'}
function api(op,body){return fetch('/admin/api/'+op,{method:body?'POST':'GET',headers:{'x-admin-key':KEY,'content-type':'application/json'},body:body?JSON.stringify(body):undefined}).then(function(r){return r.json().then(function(j){if(!r.ok)throw new Error(j.error||('HTTP '+r.status));return j})})}
function show(on){$('login').classList.toggle('hide',on);$('app').classList.toggle('hide',!on)}
function gbs(n){return ((n||0)/1073741824).toFixed(1)+' GB'}
function dur(sec){if(sec==null)return'—';sec=Math.max(0,Math.round(sec));if(sec<60)return sec+' 秒';if(sec<3600)return Math.round(sec/60)+' 分钟';return (sec/3600).toFixed(1)+' 小时'}
/* 系统卡里的凑批和批量传输（2.6）。2.9：智能凑批开着，need 是有效的凑批数（full = 固定的），带一句为什么、预计什么时候开。
   2.9 复查：「预计」只在有 why（定时任务这一轮算的计划）时写；定时任务没在跑、照 2.8 给的是硬上限，写「最晚」（以前看 full，智能凑批开着就一律写「预计」） */
function extHtml(s){var h='',t=s.pkTraffic,q=s.pkQuota,T=function(n){return (n/1099511627776).toFixed(2)+' TB'};
 if(s.cfg&&s.cfg.copyHold)h+='<div class="warn">传输先停着：'+esc(s.cfg.copyHold.why)+'</div>';
 if(s.pausedUntil)h+='<div class="warn">定时任务暂停到 '+new Date(s.pausedUntil).toLocaleString()+'，到点自己恢复</div>';
 if(t)h+='<div class="warn">'+esc(t.text)+' · '+t.waiting+' 部在等 · 下次探 '+new Date(t.nextAt).toLocaleTimeString()+'</div>';
 if(s.pkSlow)h+='<div class="warn">'+(s.pkSlow.src==='all'?'PikPak 两个来源都慢，先停着（'+s.pkSlow.waiting+' 部在等，每天试一次）':(s.pkSlow.src==='webdav'?'WebDAV':'原生接口')+' 这阵子慢，都走另一个来源')+' · '+esc(s.pkSlow.why)+'</div>';
 if(s.pkRelease)h+='<div class="warn">'+(s.pkRelease.why==='acct'?'换了 PikPak 账号':s.pkRelease.why==='slow'?'PikPak 下载又快了':'PikPak 流量恢复了')+'，分批放行：在传 '+s.pkRelease.running+' / '+s.pkRelease.cap+' 部，还有 '+s.pkRelease.waiting+' 部在排'+(s.pkRelease.repush?'，'+s.pkRelease.repush+' 部等着重新推':'')+'</div>';
 if(!t&&q&&q.used)h+='<div class="dim">PikPak 本月下载约 '+T(q.used)+(q.limit?' / '+T(q.limit):'')+(q.fullAt?' · 照这个速度 '+new Date(q.fullAt).toLocaleDateString()+' 用完':'')+(q.src==='own'?'（按传完的估的）':'')+'</div>';
 if(s.spaceFull)h+='<div class="warn">'+esc(s.spaceFull)+'</div>';
 return h}
function flowHtml(s){
 var g=s.gate||{},b=s.batch,cp=s.caps||{},c=s.cfg||{};
 var h='<div style="margin-top:6px">凑批 <b>'+(g.ready||0)+' / '+(g.need||0)+'</b>'+(c.batch?'':' <span class="warn">（批量传输关了）</span>')+
  (c.batch?(c.smart?' <span class="dim">（智能凑批'+(g.full&&g.need!==g.full?'，满批 '+g.full+' 部':'')+'）</span>':' <span class="dim">（智能凑批关了：固定凑够 '+(g.need||0)+' 部）</span>'):'')+
  (g.oldest?' · 最早的 '+ago(g.oldest)+'进来':'')+(g.launchBy?' · '+(g.why?'预计 ':'最晚 ')+new Date(g.launchBy).toLocaleTimeString()+' 开批':'')+
  (g.why?'<div class="dim">'+esc(g.why)+'</div>':'')+'</div>';
 if(b){var run=b.stage==='copy'&&!b.ended;
  h+='<div>批量 #'+b.id+' · '+(run?'<span class="ok">传输中'+(b.jobless?'（作业号未知）':'')+'</span>':b.ended?'已收尾':b.stage==='purge'?'删 PikPak':'核对中')+' · '+b.items+' 部'+
   (run?' · <b>'+gbs(b.bytes)+' / '+gbs(b.total)+'</b>（'+b.pct+'%）· '+((b.speed||0)/1048576).toFixed(1)+' MB/s · 还要 '+dur(b.eta):'')+
   (b.why?' <span class="dim">（'+esc(b.why)+'）</span>':'')+(b.err?' <span class="bad">'+esc(b.err)+'</span>':'')+(b.off?' <span class="warn">'+esc(b.off)+'</span>':'')+'</div>'}
 h+='<div class="dim">传输 Worker：'+(!cp.known?'还没问到会什么':(cp.batch?'会批量传输':'不会批量（一部一部传）')+(cp.sub?' · 剧集在 /auto/'+esc(cp.sub):cp.tfSub?' · 剧集先放 /auto（片库还没认 /auto/'+esc(cp.tfSub)+'）':' · 剧集在 /auto')+
  (cp.mismatch?' <span class="bad">剧集区名字对不上（这里 '+esc(c.tvSub)+'，传输 Worker '+esc(cp.tv)+'）</span>':'')+(cp.nofilter?' <span class="warn">rclone 不认筛选规则，'+new Date(cp.nofilter).toLocaleTimeString()+' 前一部一部传</span>':''))+'</div>';
 h+='<div class="dim">片库：'+stLine(c.tvSub,cp.stream,cp.stWhy)+(cp.stAt?' · '+ago(cp.stAt)+'记下的':'')+'</div>';
 return h}
/* 2.8：片库认不认剧集区（want = 这边配的 tvSub，st = 片库说它读的；null = 还没问到）。
   why（2.8 复查）= 片库说 '' 的时候为什么：old 老版本、off 关了 AUTO_FOLDER、flat 没开剧集区（AUTO_TV_SUB=off）；以前一律写「老版本」 */
function stLine(want,st,why){if(!want)return'剧集直接放 /auto（这边没开剧集区）';if(st==null)return'<span class="warn">还没问到片库认不认 /auto/'+esc(want)+'：剧集先放 /auto</span>';if(st===want)return'<span class="ok">片库认得 /auto/'+esc(want)+'</span>';if(st==='')return'<span class="warn">'+(why==='old'?'片库是老版本':why==='off'?'片库没开 /auto（关了 AUTO_FOLDER）':why==='flat'?'片库没开剧集区（AUTO_TV_SUB=off）':'片库不读剧集区')+'：剧集先放 /auto</span>';return'<span class="bad">片库读的是 /auto/'+esc(st)+'，和这里的 '+esc(want)+' 对不上：剧集先放 /auto</span>'}
function bar(r){var h='<div class="bar">';for(var i=1;i<=5;i++){if(i<r.step||r.state==='done')h+='<i class="on"></i>';else if(i===r.step&&r.state==='active'){var p=Math.max(0,Math.min(100,(r.pct-(i-1)*20)*5));h+='<i class="cur" style="--p:'+p+'%"></i>'}else h+='<i></i>'}return h+'</div>'}
function render(s){
 $('ver').textContent=s.ver;var c=s.cfg;
 $('pkline').innerHTML=c.pkSet?'<span class="ok">已填</span> '+esc(c.pkUser)+(c.pkToken?' · 令牌到 '+new Date(c.pkToken.exp).toLocaleTimeString():''):'<span class="warn">还没填 PikPak 账号</span>';
 if(!DIRTY){$('tpl').value=c.tpl;$('lang').value=c.lang;$('grp').value=c.grp;$('userCap').value=c.userCap;$('globalCap').value=c.globalCap;$('paused').checked=c.paused;$('autoReady').checked=c.autoReady;$('tagNames').checked=c.tagNames;
 $('pkSlots').value=c.pkSlots;$('vpsSlots').value=c.vpsSlots;
 $('batch').checked=c.batch;$('smart').checked=c.smart;$('batchMin').value=c.batchMin;$('batchMax').value=c.batchMax;$('batchWait').value=c.batchWait;
 $('xfers').value=c.xfers;$('checkers').value=c.checkers;$('basketMax').value=c.basketMax;$('tvSub').value=c.tvSub}
 var NAMES={lb:'影片库',vps:'传输（VPS）',pikpak:'PikPak',stream:'片库 / TMDB'};
 var hs=Object.keys(NAMES).map(function(k){var h=s.health[k]||{};var open=h.open&&h.open>s.now;
  return '<span class="pill '+(open?'failed':'active')+'">'+NAMES[k]+' '+(open?'熔断到 '+new Date(h.open).toLocaleTimeString():'正常')+'</span>'+
   (h.err&&h.bad&&s.now-h.bad<3600000?' <span class="dim">'+esc(h.err)+'（'+ago(h.bad)+'）</span>':'')}).join('<br>');
 var sl=s.slots||{pk:{},vps:{}};
 $('sys').innerHTML=hs+'<div style="margin-top:10px">PikPak 云下载 <b>'+sl.pk.used+' / '+sl.pk.max+'</b> · VPS 传输 <b>'+sl.vps.used+' / '+sl.vps.max+'</b>'+(sl.batch?' <span class="warn">（批量 #'+sl.batch+' 在传，单个的排队）</span>':'')+' · 排队 <b>'+s.queued+'</b>'+
  (s.tick?' · 上一轮 '+ago(s.tick.at)+'，推进 '+s.tick.done+' / 到期 '+s.tick.due+'，子请求 '+s.tick.fetches+(s.tick.over?'（用完了，'+s.tick.over+' 处留到下一轮）':'')+'，'+s.tick.ms+' ms':' · 定时任务还没跑过')+'</div>'+extHtml(s)+flowHtml(s);
 var e=s.env;$('links').innerHTML='影片库 '+esc(e.LB_BASE)+(e.LB_GATE?'':' <span class="bad">缺 LB_GATE</span>')+'<br>传输 '+esc(e.TRANSFER_BASE)+(e.LINK_KEY?'':' <span class="bad">缺 LINK_KEY</span>')+'<br>目录 /'+esc(e.AUTO_DIR)+'<br>片库 '+esc(e.STREAM_BASE);
 $('reqs').innerHTML=s.reqs.map(function(r){
  var acts=r.state==='active'?'<button class="small" data-a="now" data-id="'+r.id+'">现在</button> <button class="small" data-a="skip" data-id="'+r.id+'">换规格</button> <button class="small" data-a="cancel" data-id="'+r.id+'">取消</button>':
   (r.state!=='done'?'<button class="small" data-a="retry" data-id="'+r.id+'">重试</button> ':'')+'<button class="small" data-a="delete" data-id="'+r.id+'">删除</button>';
  return '<tr><td><div class="t">'+esc(r.title||r.tmdb)+(r.season?' · 第 '+r.season+' 季':'')+'</div><div class="dim">#'+r.id+' · '+(r.src==='tv'?'剧集':'电影')+' '+r.tmdb+' · '+ago(r.created)+'</div></td>'+
   '<td style="min-width:200px"><span class="pill '+r.state+'">'+esc(r.state==='active'?('STEP '+r.step+' · '+r.label):r.state==='done'?'已就绪':r.state==='failed'?'失败':'已取消')+'</span> <b>'+r.pct+'%</b>'+(r.pos?' <span class="dim">排队第 '+r.pos+' 位</span>':'')+bar(r)+'<div class="dim">'+esc(r.note)+(r.errs?' <span class="warn">（出错 '+r.errs+' 次）</span>':'')+'</div><div class="dim">'+(r.next&&r.state==='active'?'下次 '+new Date(r.next).toLocaleTimeString():'')+'</div></td>'+
   '<td class="mono" style="max-width:340px;word-break:break-all">'+esc(r.cur||'')+(r.item?'<div class="ok">'+(r.sub?'<span class="dim">'+esc(r.sub)+'/</span>':'')+esc(r.item)+'</div>':'')+(r.bat?'<div class="warn">批量 #'+r.bat+'</div>':'')+(r.bid?'<div class="dim">请求中心第 '+r.bid+' 次提交</div>':'')+(r.home?'<div class="dim">→ '+esc(r.home)+'</div>':'')+'<div class="dim">规格 '+(r.tried+(r.cur?1:0))+' / '+r.vers+'</div></td>'+
   '<td>'+esc((r.users||[]).join('、'))+'</td><td class="acts"><button class="small" data-a="log" data-id="'+r.id+'">日志</button> '+acts+'</td></tr>'}).join('')||'<tr><td colspan="5" class="dim">还没有请求</td></tr>';
 $('log').innerHTML=s.logs.map(function(l){return '<div><span class="dim">'+new Date(l.at).toLocaleString()+'</span> '+(l.rid?'#'+l.rid+' ':'')+esc(l.msg)+'</div>'}).join('');
}
function load(){return api('state').then(function(s){show(true);render(s)}).catch(function(e){if(/口令/.test(e.message)){show(false);$('lerr').textContent=KEY?e.message:''}else alert(e.message)})}
$('enter').onclick=function(){KEY=$('key').value.trim();try{localStorage.setItem('tjkey',KEY)}catch(e){}load()};
$('key').onkeydown=function(e){if(e.key==='Enter')$('enter').click()};
$('logout').onclick=function(){KEY='';try{localStorage.removeItem('tjkey')}catch(e){}show(false)};
$('refresh').onclick=load;
$('tick').onclick=function(){this.disabled=true;var b=this;api('tick',{}).then(function(r){b.disabled=false;load()}).catch(function(e){b.disabled=false;alert(e.message)})};
$('savePk').onclick=function(){var u=$('pkUser').value.trim(),p=$('pkPass').value;if(!u&&!p)return;var body={};if(u)body.pkUser=u;if(p)body.pkPass=p;api('cfg',body).then(function(s){$('pkUser').value='';$('pkPass').value='';$('pkres').innerHTML='<span class="ok">已保存</span>';render(s)}).catch(function(e){$('pkres').innerHTML='<span class="bad">'+esc(e.message)+'</span>'})};
$('testPk').onclick=function(){$('pkres').textContent='…';api('pk',{}).then(function(r){$('pkres').innerHTML=r.ok?'<span class="ok">登录成功</span> '+(r.limit?(r.usage/1073741824).toFixed(1)+' / '+(r.limit/1073741824).toFixed(0)+' GB':'')+(r.auto?(r.auto.same?' · /auto 对得上':' <span class="bad">'+esc(r.auto.hint||r.auto.err||'')+'</span>'):''):'<span class="bad">'+esc(r.err||'')+'</span>'}).catch(function(e){$('pkres').innerHTML='<span class="bad">'+esc(e.message)+'</span>'})};
$('testLinks').onclick=function(){$('links').textContent='…';api('links',{}).then(function(r){$('links').innerHTML='影片库：'+(r.lb.ok?'<span class="ok">通</span> · PikPak '+esc(r.lb.pikpak):'<span class="bad">'+esc(r.lb.err)+'</span>')+'<br>传输：'+(r.transfer.ok?'<span class="ok">通</span> · rclone '+esc(r.transfer.rclone)+' · '+esc(r.transfer.core):'<span class="bad">'+esc(r.transfer.err)+'</span>')+'<br>片库：'+(r.stream.ok?(r.stream.off?'<span class="warn">不收录 /auto</span> · '+esc(r.stream.why):'<span class="ok">通</span> · 收录 '+esc(r.stream.root)+'，传完就能播放')+('tvSub' in r.stream?' · '+stLine(r.stream.want,r.stream.tvSub,r.stream.tvWhy):''):'<span class="bad">'+esc(r.stream.err)+'</span>')}).catch(function(e){$('links').textContent=e.message})};
$('saveCfg').onclick=function(){api('cfg',{tpl:$('tpl').value,lang:$('lang').value,grp:$('grp').value,userCap:$('userCap').value,globalCap:$('globalCap').value,pkSlots:$('pkSlots').value,vpsSlots:$('vpsSlots').value,paused:$('paused').checked,autoReady:$('autoReady').checked,tagNames:$('tagNames').checked,
 batch:$('batch').checked,smart:$('smart').checked,batchMin:$('batchMin').value,batchMax:$('batchMax').value,batchWait:$('batchWait').value,xfers:$('xfers').value,checkers:$('checkers').value,basketMax:$('basketMax').value,tvSub:$('tvSub').value}).then(function(s){DIRTY=false;$('cfgres').innerHTML='<span class="ok">已保存</span>';render(s)}).catch(function(e){$('cfgres').innerHTML='<span class="bad">'+esc(e.message)+'</span>'})};
$('add').onclick=function(){api('add',{src:$('addSrc').value,id:$('addId').value,season:$('addSeason').value}).then(function(r){$('addres').textContent=r.joined?'已经在进行中':'已添加';load()}).catch(function(e){$('addres').textContent=e.message})};
$('reqs').onclick=function(e){var b=e.target.closest('button[data-a]');if(!b)return;var a=b.dataset.a,id=+b.dataset.id;
 if(a==='log'){api('log?id='+id).then(function(r){alert(r.items.map(function(l){return new Date(l.at).toLocaleString()+'  '+l.msg}).join('\\n')||'没有日志')});return}
 if((a==='delete'||a==='cancel')&&!confirm(a==='delete'?'删除这条记录？':'取消这条请求？（PikPak 上下了一半的会删掉）'))return;
 api('req',{id:id,act:a}).then(load).catch(function(e){alert(e.message)})};
if(KEY)load();else show(false);
setInterval(function(){if(KEY&&!document.hidden&&!$('app').classList.contains('hide'))load()},15000);
</script></body></html>`;
