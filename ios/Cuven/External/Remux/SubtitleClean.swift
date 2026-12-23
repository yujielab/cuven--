import Foundation

/// 字幕清洗：字幕组署名、发布 / 来源声明、网址、广告、水印。和 Worker 的 subClean 是同一套（规则的来历写在那边），
/// 改一边另一边也要改。按行打分，过线就删那一行；一条里的行删光了（或只剩装饰符号）就整条不要：
/// 片头片尾（各 4 分钟、最前最后各 6 条）过 3 分就删，挂得特别久的过 2 分；正片中间过 4 分才删，台词不会误伤
enum SubtitleClean {
    typealias Units = RemuxText.Units

    struct Rule {
        var pattern: RemuxPattern
        var source: String
        var flags: String
        var weight: Int
        /// 只认一句话的开头：行首的英文署名，上一行没说完接下来的不算
        var opening: Bool

        init(_ source: String, _ weight: Int, _ flags: String = "", opening: Bool = false) {
            pattern = RemuxPattern(source, flags)
            (self.source, self.flags, self.weight, self.opening) = (source, flags, weight, opening)
        }
    }

    private static let edge = 240.0, edgeCount = 6, long = 8.0, near = 12.0
    /// 这么长的一行不会是给人看的台词：不打分，正则在它上面也跑得慢
    private static let longest = 4000

    private static let domains = "com|net|org|cn|cc|tv|la|io|info|xyz|top|vip|club|site|link|ru|tw|hk|me|mx|ag|lt|sx|ws|pw|app|biz|uk|jp|kr|eu|nz|vn|gg|tk|icu|cyou|asia|mobi|wang|ltd|online|store"

    static let rules: [Rule] = [
        // 网址：带协议 / www 的一定是；裸域名只认常见后缀（e.g. / Mr.Smith 这类不会命中）
        .init(#"(?:https?:\/\/|www\.)[^\s]+"#, 4, "i"),
        .init(#"(?:^|[^\w@.\-])[a-z0-9][\w-]{1,62}\.(?:\#(domains))(?:\/[^\s]*)?(?![\w.])"#, 3, "i"),
        // 躲过滤的网址：www 后面拿空格 / 逗号 / 句号 /「点」隔开；「xx点com」
        .init(#"www\s*[.,。·点]\s*[a-z0-9-]{2,}\s*[.,。·点]\s*[a-z]{2,6}(?![a-z])"#, 4, "i"),
        .init(#"[a-z0-9-]{2,40}\s?(?:[。·点]|\(dot\)|\[dot\])\s?(?:com|net|org|cn|cc|tv)(?![a-z])"#, 3, "i"),
        // 字幕组 / 压制组 / 翻译组
        .init(#"字幕[组組社团團坊侠俠]|翻[译譯][组組]|[压壓]制[组組]|(?:^|[^a-z])(?:fansub|sub(?:s|titles?)?\s*team)(?:[^a-z]|$)"#, 4, "i"),
        // 认得出名字的字幕站 / 字幕组（这些词不会出现在台词里）
        .init(#"人人影[视視]|YYeTs|破[烂爛]熊|射手[网網]|字幕(?:[库庫吧网網]|天堂)|SubHD|zimuku|assrt|天天美[剧劇]|美[剧劇]天堂|澄空[学學][园園]|[圣聖]城家[园園]|FRDS|CMCT|HDChina|OurBits|SweetSub|A4Sub|[凤鳳][凰凰]天使|TSKS|[诸諸]神字幕|追新番|[韩韓][剧劇]TV"#, 4, "i"),
        // 盗版片源站：不会出现在台词里的名字 4 分；说得通是台词的（「电影天堂」）3 分，只在片头片尾删
        .init(#"dytt|dygod|ygdy8|btbtt|rarbg|1337x|\bEZTV\b|\bYIFY\b|\bYTS\b|BT天堂|高清MP4吧|6v[电電]影|66影[视視]|80s手[机機]|比特大雄|音范[丝絲]|哔嘀影[视視]|低端影[视視]|奈[飞飛]工[厂廠]|茶杯狐|3E帝[国國]|[飘飄]花[电電]影"#, 4, "i"),
        .init(#"[电電]影天堂|[阳陽]光[电電]影(?![节節院])|[迅訊]雷[电電]影|高清之家|[蓝藍]光[网網]"#, 3),
        // 英文字幕站与 OpenSubtitles 自己插的广告（这些说法不会出现在台词里）
        .init(#"open[\s-]*subtitles|osdb\.link|subscene|addic7ed|podnapisi|\bsubdl\b|yifysubtitles|tvsubtitles|advertise your product|become (?:a )?vip member|rate this subtitle|help other users to choose|get (?:the )?(?:latest|more) subtitles|best subtitles? (?:at|on|from)|subtitles for any video|free browser extension|watch any video online|nord\s*vpn|implement rest api|remove all ads from|americas\s*cardroom|million dollar sunday|(?:movies|tv series|tv shows),? (?:and|&) live sports"#, 4, "i"),
        // 英文署名：只认行首（台词里也会有「corrected by the teacher」）。几个动词连着写的也认：sync, corrected by / Fixed & Synced by
        .init(#"^[\s\-=~*#\[(]*(?:(?:[a-z]+(?:\s*[,&+\/]\s*|\s+and\s+))*(?:(?:re-?)?sync(?:ed|hronized|hronised)?|corrected|ripp?ed|encoded)(?:(?:\s*[,&+\/]\s*|\s+and\s+)[a-z-]+)* by\b|re-?sync(?:ed)? for\b|(?:(?:english|chinese|spanish|french|german|italian|portuguese|dutch|arabic) )?(?:subtitles?|subs|captions?) (?:by|from|ripped|synced|corrected|edited|translated|improved|adapted|downloaded)\b|captioned by|closed captions? (?:provided )?by|captioning (?:sponsored|made possible|provided|performed) by)"#, 4, "i", opening: true),
        .init(#"^[\s\-=~*#\[(]*(?:downloaded from|transcri(?:pt|bed) by|provided by|(?:improved|adapted|tweaked|reviewed|polished|fixed|extracted|uploaded|converted) by)\b"#, 3, "i", opening: true),
        // 声明：学习交流 / 禁止商用 / 下载后删除 / 请勿转载（「仅供参考」「未经授权」「不得入内」是台词里的常用语，不算）
        .init(#"仅供(?:学习|交流|研究|[试試]看)|僅供(?:學習|交流|研究|試看)|(?:禁止|[严嚴]禁|不得|[请請]勿|切勿)(?:用于|用於|作)?(?:任何)?(?:商业|商業)(?:用途)?|(?:请|請)(?:于|於)下[载載]|24\s*小[时時]内?(?:删除|刪除)|(?:禁止|[严嚴]禁|[请請]勿|[谢謝][绝絕]|不得)(?:任何形式的?|私自|擅自)?(?:[转轉][载載]|二次上[传傳]|二[传傳])"#, 4),
        .init(#"版[权權](?:归|歸)|[转轉][载載](?:请|請)[注註]明|(?:本|此)(?:资源|資源|视频|視頻|影片)(?:来自|來自|由|首[发發]|仅|僅)|(?:资源|資源)(?:来自|來自)"#, 3),
        .init(#"[扫掃][码碼](?:关注|關注|加入|进群|進群)"#, 4),
        .init(#"二[维維][码碼]|(?:[购購][买買]|支持)正版"#, 2),
        // 引流：QQ 群 / 群号 / QQ 号 / 微信号最像广告；公众号、微博、淘宝、招人在台词里也会出现，只在片头片尾删
        .init(#"(?:QQ|Q)\s*群|群[号號]\s*[:：]?\s*\d|t\.me\/|(?:QQ|扣扣)\s*[号號]?\s*[:：]?\s*\d{5,12}|(?:微信|V信|VX|薇信|威信|wechat|weixin)\s*(?:[号號]|ID)?\s*[:：]\s*[\w\-]{4,}|(?:\bTG|telegram)\s*(?:群|[频頻]道)|(?:\bTG|telegram)\s*[:：]?\s*@\w"#, 4, "i"),
        .init(#"微信\s*(?:公众号|公眾號|号|號)|公众号|公眾號|微博\s*[@：:]|新浪微博|[电電][报報]群"#, 3),
        .init(#"更多(?:中文|精彩|好看|高清|影[视視]|美[剧劇]|[电電]影|资源|資源)*(?:字幕|资源|資源|影片|[电電]影|美[剧劇])?\s*(?:请|請)?\s*(?:访问|訪問|关注|關注|搜索|下[载載]|登[录錄])|(?:欢迎|歡迎)(?:关注|關注|订阅|訂閱)"#, 3),
        // 视频站 / 社交账号：带冒号、@、ID、账号的是在报账号；「YouTube 频道」「B 站主页」台词里也说，弱信号
        .init(#"(?:B站|bilibili|哔哩哔哩|嗶哩嗶哩|抖音|快手|小[红紅][书書]|西瓜[视視][频頻]|[头頭][条條][号號]|知乎|豆瓣|YouTube|油管|Twitter|推特|Instagram|Facebook|Patreon|[爱愛][发發][电電])\s*(?:U?ID|[账賬帳][号號]|搜索?|[关關]注|[:：@])"#, 3, "i"),
        .init(#"(?:B站|bilibili|哔哩哔哩|嗶哩嗶哩|抖音|快手|小[红紅][书書]|西瓜[视視][频頻]|YouTube|油管|Patreon|[爱愛][发發][电電])\s*(?:UP主?|[频頻]道|主[页頁]|[订訂][阅閱])"#, 2, "i"),
        .init(#"淘[宝寶]|招募|招聘|招新|[诚誠][聘招]|加入我[们們]"#, 2),
        // 推广 / 商务 / 广告合作、广告位招租（后面接「的 / 得 / 人 / 了」的是在说事：「商务合作的事明天再谈」）
        .init(#"(?:推[广廣]|[广廣]告|商[务務]|[赞贊]助)\s*(?:合作|洽[谈談]|投放|招商|[联聯][系繫絡络]|[咨諮][询詢]|[热熱][线線])(?![的得人了吗嗎呢])|(?:合作|[广廣]告|推[广廣])洽[谈談](?![的得了吗嗎呢])|洽[谈談]合作(?![的得了吗嗎呢])|[广廣]告位\s*(?:招租|出租|招商|合作)"#, 3),
        // 联系方式：「请联系……邮箱 / QQ / 微信」「邮箱：」「联系方式：」
        .init(#"(?:[请請]|[欢歡]迎|可)(?:[联聯][系繫絡络]|[咨諮][询詢]|致[电電])[^,.!?。，！？]{0,16}(?:[邮郵]箱|信箱|e-?mail|QQ|微信|[电電][话話]|客服)"#, 3, "i"),
        .init(#"(?:[邮郵]箱|信箱|e-?mail|[联聯][系繫](?:方式|[电電][话話]|QQ|微信|[邮郵]箱)|投稿|客服(?:QQ|微信|[电電][话話])?)\s*[:：]"#, 3, "i"),
        // 邮箱地址：台词里也会念邮箱，弱信号；整行就是一个邮箱再加一分
        .init(#"[\w.+\-]+@[\w\-]+(?:\.[\w\-]+)+"#, 2),
        .init(#"^[\s\-=~*#★☆◆◇■□●○【\[(（<《]*[\w.+\-]+@[\w\-]+(?:\.[\w\-]+)+[\s\-=~*#★☆◆◇■□●○】\])）>》]*$"#, 1),
        // 看片 / 下载引流：这些词台词里也说（「免费下载的东西别乱点」），各算弱信号；广告多半两样都提，或者带着网址 / 站名
        .init(#"在[线線](?:[观觀]看|播放|看片)|免[费費](?:[观觀]看|在[线線]|看片)|手[机機]看片|看片神器"#, 2),
        .init(#"(?:高清|免[费費]|[迅訊]雷|BT|[种種]子|磁力|[网網][盘盤])\s*下[载載]|磁力[链鏈]|[网網][盘盤](?:[链鏈]接|提取|[资資]源)|提取[码碼]|下[载載]地址|最新(?:[电電]影|影片|大片|美[剧劇]|[剧劇]集)(?:下[载載]|[资資]源|在[线線]|免[费費]|[抢搶]先)"#, 2, "i"),
        // 博彩广告（盗版片源的字幕里最常见的一类）：「注册送彩金」「在线发牌」这类说法不会是台词；
        // 场子 / 玩法的名字（「六合彩」「娱乐城」）与招徕的字眼（「彩金」「美女荷官」）赌片里也说，各算弱信号，凑到一起才删
        .init(#"(?:注[册冊]|[开開][户戶]|首存|充值)\s*(?:就|即|立|免[费費])?(?:送(?![货貨达達到])|返(?![回还還]))|送彩金|在[线線][发發]牌|官方直[营營]|(?:最新|唯一|永久)(?:[网網]址|官[网網]|域名)"#, 4),
        .init(#"六合彩|[娱娛][乐樂]城|博彩|棋牌|百家[乐樂]|[时時]{2}彩|北京[赛賽][车車]"#, 2),
        .init(#"彩金|[体體]育投注|(?:真人|性感|美女)荷官"#, 2),
        .init(#"(?:官[网網]|[网網]址|[网網]站|主[页頁])\s*[:：]"#, 3),
        // 翻译说明：机翻 / 人工翻译 / 如有错误欢迎指正（片头片尾才删）
        .init(#"机器翻[译譯]|機器翻[譯译]|[机機]翻|AI\s*翻[译譯]|人工(?:翻[译譯]|听[译譯]|聽[譯译])|(?:如有|若有)(?:错误|錯誤|不[当當]|疏漏)|(?:欢迎|歡迎)指正"#, 3, "i"),
        // 鸣谢 / 感谢观看：弱信号，靠「挂得久」或「挨着署名块」才删
        .init(#"感[谢謝](?:观看|觀看|收看|大家|所有|各位|以下)|(?:谢谢|謝謝)(?:观看|觀看|收看)|[鸣鳴][谢謝]|特[别別]感[谢謝]|thanks? for watching"#, 2, "i"),
        // 「本字幕由……」
        .init(#"^(?:本|此)?字幕(?:由|仅|僅|来自|來自|出自|提供|制作|製作|翻[译譯])"#, 4),
        // 文件名 / 片源规格（一行里出现两个以上才算）
        .init(#"(?:\b(?:480p|720p|1080[pi]|2160p|4K|BluRay|Blu-ray|BDRip|WEB-?DL|WEBRip|HDTV|x26[45]|H\.?26[45]|HEVC|AVC|REMUX|DTS(?:-HD)?|TrueHD|Atmos|DDP?5\.1|AAC)\b.*){2}"#, 4, "i"),
        // 英文署名「Translated by」：台词里也可能出现，只在片头片尾删
        .init(#"^[\s\-=~*#\[(]*(?:translated|translation|transcribed|timed|typeset|edited|proofread|subtitled|captioned) by\b"#, 3, "i", opening: true),
        // 「×× 出品 / 发布 / 首发 / 压制 / 荣誉出品」结尾
        .init(#"(?:出品|[发發]布|首[发發]|[压壓]制|[荣榮]誉出品|[倾傾]情奉[献獻]|[独獨]家(?:首[发發]|[发發]布)?|呈[现現]|presents?|releases?d?)\s*$"#, 2, "i"),
        // 署名常用的机构字眼 / 英文缩写
        .init(#"影[视視]|字幕|[论論][坛壇]|社[区區]|[网網]站|工作室|部落|[联聯]盟|小[组組]|家[园園]|\bTV\b|\bSub\b|\bTeam\b|\bHD\b"#, 1, "i"),
        // @账号 水印
        .init(#"(?:^|[\s【\[(（「『])@[\w一-鿿]{2,}"#, 2),
        // 整行只是装饰包着的一小段：【……】、==……==、★……★
        .init(#"^[\s\-=~*#★☆◆◇■□●○【\[]{1,}.{1,40}[\s\-=~*#★☆◆◇■□●○】\]]{1,}$"#, 1),
    ]

    // 职位。字幕组自己的（翻译、校对、时间轴……）没有冒号也认；片子的职员表里也有的（监制、制作、出品……）与「字幕」
    // 要带冒号，或者整行只有它（名字在下一行）
    private static let fan = "翻[译譯]|校[对對订訂]|[时時][间間]?[轴軸]|[调調打校][轴軸]|[轴軸]校|[压壓]制|后期|後期|特效|片源|[听聽][译譯翻写寫]|[终終][审審校]|[总總]校|主[翻校]|翻校|校[译譯]|初翻|[润潤]色|繁化|嵌字"
    private static let all = fan + "|字幕|[总總][监監]|[监監]制|美工|策[划劃]|[审審]核|整理|制作|製作|出品|[发發]布|首[发發]|分割|上[传傳]|[协協][调調]|[统統][筹籌]|海[报報]"
    private static func role(_ set: String) -> String { "(?:字幕|本[片集剧劇]|中文|[总總]|主|[责責]任|后期|後期)?(?:\(set))(?:人[员員]|[组組]|者)?" }
    private static func roles(_ set: String, _ sep: String) -> String { "\(role(set))(?:\\s*[\(sep)]\\s*\(role(set)))*" }
    private static let lead = #"[\s\-=~*#★☆◆◇■□●○【\[(（]*"#
    private static let trail = #"[\s\-=~*#★☆◆◇■□●○】\])）]*"#

    /// 职位 + 冒号开头：翻译：/ 校对：/ Translated: / Timing:
    static let roleColon = Rule(#"^\#(lead)(?:\#(roles(all, #"\/&、·+,|\s"#))|Translat(?:ion|ed|ors?)|Subtitles?|Timing|Typeset(?:ting)?|Encod(?:e|ing|er)|QC|Editor|Edit(?:ing)?|Proofread(?:ing|er)?|Sync)\s*[:：]"#, 3, "i")
    /// 整行只有职位（名字在下一行）
    static let roleHead = Rule(#"^\#(lead)\#(roles(all, #"\/&、·+,|\s"#))\s*[:：]?\#(trail)$"#, 3)
    /// 职位 + 空格 + 名字（没有冒号）
    static let roleGap = Rule(#"^\#(lead)\#(roles(fan, #"\/&、·+|"#)) \S"#, 2)
    /// 后面跟了两个以上的名字，或者一个英文 ID
    static let roleNames = Rule(#"^\#(lead)\#(roles(fan, #"\/&、·+|"#)) (?:\S+ \S|.*[a-z][\w.\-]{2,})"#, 3, "i")
    /// 整行就是一个发布组名 / 字幕规格
    static let group = Rule(#"^(?:TLF|SPARKS|GECKOS|FGT|NTb|FLUX|CMRG|EVO|ION10|PSA|YTS(?:\.\w+)?|YIFY|RARBG|ETRG|TGx|QxR|Tigole|UTR|BeyondHD|ADWeb|HHWEB|M-?Team|WiKi|TTG|CHD|HDSky|FFans|PTer|BtsTV|LeagueWEB|NGB|原[创創]翻[译譯]|中英(?:双语|雙語)?字幕|(?:双语|雙語)字幕|特效字幕|精校版?|校[对對]版|中文字幕|英文字幕|(?:[简簡繁][体體]|官方|[国國][语語]|[粤粵][语語]|[简簡繁][英日韩韓])(?:中文|中字|双语|雙語|字幕|特效)+)$"#, 3, "i")
    /// ASS 矢量绘图（{\p1} 之后的路径指令）
    static let drawing = Rule(#"^(?:[mnlbsp](?:\s+-?\d+(?:\.\d+)?)+\s*)+c?$"#, 9, "i")
    /// 像一句台词：人称、语气词结尾、问号叹号结尾、对白横杠、英文的人称与口语
    static let talk = Rule(#"[我你您他她咱俺]|[吗嗎呢吧啊呀嘛哦哇啦咯][?!。，,…~]*\s*$|[?!]\s*$|^[-–—]\s|\b(?:I|I'm|I'll|you|we|he|she|they|me|my|your|our|don't|can't|let's|yeah|okay)\b"#, -1, "i")
    /// 长得像水印：包在括号 / 装饰符里、带 @、像网址、一串大写缩写
    static let mark = Rule(#"^[\s\[【(（<《「『★☆◆◇■□●○=\-~*#|]|[\]】)）>》」』★☆◆◇■□●○=\-~*#|]\s*$|@\S|www\.|\.(?:com|net|org|cn|tv|cc|la|me)\b|\b[A-Z]{3,}\b"#, 0)
    /// 整行只有排开的两到四个字（「海 报」「鸣 谢」）
    static let spacedOnly = Rule(#"^[一-鿿](?: [一-鿿]){1,3}$"#, 2)
    /// 一句话说完了：句末标点收尾（打分用的文字里全角已经折成半角）
    static let stop = Rule(#"[.!?…。:;"”’)\]♪]\s*$"#, 0)
    /// 明摆着是对白：问号 / 叹号 / 句号收尾、对白横杠
    static let say = Rule(#"[?!。]\s*$|^[-–—]\s"#, 0)
    /// ASS 里专门放署名 / 广告的样式（Staff、Credit、字幕组……）：整条不要
    static let staff = Rule(#"^(?:staff\w*|credits?|ads?|advert\w*|promo\w*|制作人?[员員]?|製作人?[員员]?|字幕[组組]|广告|廣告|声明|聲明|信息|資訊|资讯|info)$"#, 0, "i")

    private static let decor = Set(##" -=~*#★☆◆◇■□●○【】[]()（）<>《》|_.·•…!！?？,，、:：;；'"“”‘’"##.utf16)
    private static let markNoise = Set(##"-=~*#★☆◆◇■□●○【】[]()<>《》「」『』|_.·•…!?,、:;'"“”‘’"##.utf16)
    private static let opens = Set("-=~*#★☆◆◇■□●○【[(（".utf16), closes = Set("-=~*#★☆◆◇■□●○】])）".utf16)

    /// 整行只有装饰符号
    private static func isDecor(_ u: Units) -> Bool { u.allSatisfy { RemuxText.isSpace($0) || decor.contains($0) } }

    // MARK: 打分

    /// 打分用的那一份文字：去标签 / 实体 / 零宽字符，全角折半角，空白收成一个
    static func flatten(_ line: Units) -> Units {
        let u = RemuxText.tagless(line)
        var out: Units = [], i = 0, blank = false
        out.reserveCapacity(u.count)
        while i < u.count {
            var c = u[i]
            i += 1
            if c == 0x26 {
                for (e, n) in [("&amp;", 5), ("&lt;", 4), ("&gt;", 4), ("&nbsp;", 6)] as [(StaticString, Int)] where RemuxText.has(u[...], i - 1, e) {
                    i += n - 1
                    c = 0x20
                    break
                }
            }
            if (0x200B...0x200F).contains(c) || c == 0x2060 || c == 0xFEFF { continue }
            if (0xFF01...0xFF5E).contains(c) { c -= 0xFEE0 }
            if RemuxText.isSpace(c) { blank = true; continue }
            if blank, !out.isEmpty { out.append(0x20) }
            blank = false
            out.append(c)
        }
        return out
    }

    /// 一个字一个空格排开的汉字（「翻 译」）并回去
    static func join(_ u: Units) -> Units {
        func han(_ i: Int) -> Bool { i >= 0 && i < u.count && RemuxText.isHan(u[i]) }
        var out: Units = [], i = 0
        out.reserveCapacity(u.count)
        while i < u.count {
            out.append(u[i])
            if han(i), !han(i - 1) {
                while i + 2 < u.count, u[i + 1] == 0x20, han(i + 2), !han(i + 3) {
                    out.append(u[i + 2])
                    i += 2
                }
            }
            i += 1
        }
        return out
    }

    struct Info {
        /// 原来那一行、打分用的文字、分数（≥ 9：不是给人看的字，哪儿都删）
        var line: Units = [], text: Units = [], score = 0
        /// 职位行
        var role = false
        /// 整行只有职位，名字在下一行：删它的时候同一条里下面的一起删
        var head = false
    }

    /// continued：上一行没说完接下来的（小写开头、上一行没有句末标点），行首的英文署名不算
    static func score(_ line: Units, continued: Bool) -> Info {
        let flat = flatten(line)
        var x = Info(line: line, text: join(flat))
        let t = x.text
        guard !t.isEmpty, t.count <= longest else { return x }
        let s = RemuxText.string(t), bad = t.reduce(0) { $0 + ($1 == 0xFFFD ? 1 : 0) }
        if drawing.pattern.test(s) || (bad > 0 && bad * 3 >= t.count) { x.score = 9; return x }
        var n = 0, strong = false
        for r in rules where !(r.opening && continued) && r.pattern.test(s) {
            n += r.weight
            if r.weight >= 4 { strong = true }
        }
        var core = t[...]
        while let c = core.first, RemuxText.isSpace(c) || opens.contains(c) { core.removeFirst() }
        while let c = core.last, RemuxText.isSpace(c) || closes.contains(c) { core.removeLast() }
        if group.pattern.test(RemuxText.string(Units(core))) { n += group.weight; strong = true }
        x.head = roleHead.pattern.test(s)
        if x.head || roleColon.pattern.test(s) {
            n += 3
            x.role = true
        } else if roleGap.pattern.test(s) {
            n += roleNames.pattern.test(s) ? 3 : 2
            x.role = true
        } else if spacedOnly.pattern.test(RemuxText.string(flat)) {
            // 认不出的职位（「海 报」）：挨着署名块才删
            n += 2
            x.head = true
        }
        // 字是排开写的（翻 译）：台词不会这么排
        if x.role, flat != t { n += 1; strong = true }
        if n > 0, !strong, talk.pattern.test(s) { n -= 1 }
        x.score = n
        return x
    }

    /// 比「是不是同一行水印」时用的：小写、去掉标点
    private static func markKey(_ t: Units) -> Units {
        RemuxText.string(t).lowercased().utf16.filter { !RemuxText.isSpace($0) && !markNoise.contains($0) }
    }

    // MARK: 清洗

    /// duration：片长（秒），0 = 不知道，按最后一条的结束算。
    /// partial：手上只有一段窗口里的几条（内封字幕逐段读），只按时间认片头片尾，不认名次、不认水印
    static func clean(_ cues: [RemuxCue], duration: Double, partial: Bool = false) -> [RemuxCue] {
        let list = cues.filter { !$0.text.isEmpty }.map { c in
            // 标签去掉以后又拼出来的 \N、\h：再收拾一遍
            guard c.text.utf8.contains(0x5C), let l = RemuxText.leftover(Units(c.text.utf16)) else { return c }
            return RemuxCue(start: c.start, end: c.end, text: RemuxText.string(RemuxText.escape(l.text)),
                            settings: c.settings.isEmpty && l.top ? RemuxSubtitles.top : c.settings)
        }.filter { !$0.text.isEmpty }
        let end = duration > 0 ? duration : partial ? 0 : list.reduce(0) { max($0, $1.end) }
        // 先后按开始时间，一样的保持原来的次序
        let order = list.indices.sorted { (list[$0].start, $0) < (list[$1].start, $1) }
        var rank = [Int](repeating: 0, count: list.count)
        for (r, i) in order.enumerated() { rank[i] = r }

        // 逐行打分。before = 这一行前面那句话的最后一行（同一条里的上一行，或紧挨着的上一条）
        var lines = [[Info]](repeating: [], count: list.count)
        var previousEnd = -Double.infinity, previous: Units = []
        for i in order {
            var before = list[i].start - previousEnd <= 1 ? previous : []
            lines[i] = RemuxText.lines(Units(list[i].text.utf16)).map { l in
                let first = RemuxText.tagless(l).first { !RemuxText.isSpace($0) } ?? 0
                let half = !before.isEmpty && (0x61...0x7A).contains(first) && !stop.pattern.test(RemuxText.string(before))
                let x = score(l, continued: half)
                if !x.text.isEmpty { before = x.text }
                return x
            }
            previousEnd = list[i].end
            previous = before
        }

        let marks = partial || order.count < 20 ? [] : watermarks(list, order, lines, end)

        func isEdge(_ i: Int) -> Bool {
            list[i].start < edge || (end > 0 && list[i].end > end - edge) || (!partial && (rank[i] < edgeCount || rank[i] >= order.count - edgeCount))
        }
        var kill = [Set<Int>](repeating: [], count: list.count)
        var gone = [Bool](repeating: false, count: list.count)
        // 一条里有行要删：剩下带署名味道的（@账号、邮箱、鸣谢）也不留；整行只有职位的那一行删了，它下面的名字往下都删。
        // 回这一条是不是删干净了
        func spread(_ i: Int) -> Bool {
            if kill[i].isEmpty { return false }
            for (j, x) in lines[i].enumerated() where x.score >= 2 { kill[i].insert(j) }
            if let h = lines[i].indices.first(where: { lines[i][$0].head && kill[i].contains($0) }) { kill[i].formUnion(h..<lines[i].count) }
            return lines[i].enumerated().allSatisfy { kill[i].contains($0.offset) || $0.element.text.isEmpty || isDecor($0.element.text) }
        }
        for i in order {
            let bar = !isEdge(i) ? 4 : list[i].end - list[i].start >= long ? 2 : 3
            for (j, x) in lines[i].enumerated() {
                if x.score >= bar || (!marks.isEmpty && !x.text.isEmpty && marks.contains(markKey(x.text))) { kill[i].insert(j) }
            }
            gone[i] = spread(i)
        }

        // 一串职位行（「翻译 张三」「校对 李四」，各自只有 2 分）：片头片尾前后挨着的互相作证，一起删
        func roles(_ i: Int) -> [Int] { lines[i].indices.filter { lines[i][$0].role && lines[i][$0].score >= 2 } }
        func roleNear(_ r: Int, _ s: Double) -> Bool {
            order.indices.contains(r) && abs(list[order[r]].start - s) <= near && !roles(order[r]).isEmpty
        }
        let run = order.indices.filter { r in
            let i = order[r], s = list[i].start
            return !gone[i] && isEdge(i) && roles(i).contains { !kill[i].contains($0) } && (roleNear(r - 1, s) || roleNear(r + 1, s))
        }.map { order[$0] }
        for i in run {
            kill[i].formUnion(roles(i))
            gone[i] = spread(i)
        }

        // 只有职位的一条删了，名字另起一条、时间一模一样的（ASS 里分开排版的署名卡）一起删；明摆着是对白的不动
        for r in order.indices {
            let i = order[r]
            guard gone[i], lines[i].last(where: { !$0.text.isEmpty })?.head == true else { continue }
            for d in [-1, 1] {
                var q = r + d
                while order.indices.contains(q), abs(list[order[q]].start - list[i].start) <= 0.1 {
                    let j = order[q]
                    q += d
                    if gone[j] || abs(list[j].end - list[i].end) > 0.1 || lines[j].contains(where: { say.pattern.test(RemuxText.string($0.text)) }) { continue }
                    kill[j].formUnion(lines[j].indices)
                    gone[j] = true
                }
            }
        }

        // 署名块：片头片尾，挨着一条删干净的，带署名味道的行一起删；连着的一串要传两轮
        for _ in 0..<2 {
            for r in order.indices {
                let i = order[r]
                if gone[i] || !isEdge(i) { continue }
                guard [r - 1, r + 1].contains(where: { order.indices.contains($0) && gone[order[$0]] && abs(list[order[$0]].start - list[i].start) <= near })
                else { continue }
                let more = lines[i].indices.filter { lines[i][$0].score >= 2 && !kill[i].contains($0) }
                if more.isEmpty { continue }
                kill[i].formUnion(more)
                gone[i] = spread(i)
            }
        }

        return list.indices.compactMap { i in
            if kill[i].isEmpty { return list[i] }
            if gone[i] { return nil }
            let left = lines[i].indices.filter { !kill[i].contains($0) }.map { lines[i][$0].line }.joined(separator: [0x0A])
            let text = RemuxText.trim(Units(left))
            if isDecor(RemuxText.tagless(text)) { return nil }
            var c = list[i]
            c.text = RemuxText.string(RemuxText.escape(text))
            return c
        }
    }

    /// 水印：整份字幕里反复出现（至少 3 条、首尾隔得远）、自己又带点署名味道的同一行。「好的」「什么？」这种高频台词 0 分，不受影响
    private static func watermarks(_ list: [RemuxCue], _ order: [Int], _ lines: [[Info]], _ end: Double) -> Set<Units> {
        struct Seen { var count = 1, first: Double, last: Double, score: Int, text: Units }
        var seen: [Units: Seen] = [:]
        for i in order {
            var once = Set<Units>()
            for x in lines[i] {
                let k = markKey(x.text)
                if k.count < 2 || !once.insert(k).inserted { continue }
                if seen[k] == nil { seen[k] = Seen(first: list[i].start, last: list[i].start, score: x.score, text: x.text) }
                else { seen[k]?.count += 1; seen[k]?.last = list[i].start }
            }
        }
        let span = min(600, max(60, end * 0.2))
        return Set(seen.filter { _, e in
            e.count >= 3 && e.last - e.first >= span && (e.score >= 2 || (e.score >= 1 && mark.pattern.test(RemuxText.string(e.text))))
        }.keys)
    }
}
