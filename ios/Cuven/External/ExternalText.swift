import Foundation

/// 外接影片库里给人看的字：出错时说什么、播放器菜单里音轨和字幕叫什么。
/// 只说人能动手的那句话；状态码、服务器的原话、文件名都不出（诊断里另有 code）
extension ExternalError {
    /// 取消了不算错：空的
    var message: String {
        switch self {
        case .badAddress: return L("地址不正确。请检查后重试。")
        case .unreachable: return L("无法连接服务器。请检查地址和网络连接后重试。")
        case .localNetworkDenied: return L("请在「设置」中允许 Cuven 访问本地网络。")
        case .untrusted: return L("无法验证此服务器的身份。")
        case .signIn: return L("用户名或密码不正确。")
        case .forbidden: return L("此账户没有访问权限。")
        case .notServer: return L("在此地址没有找到服务器。请检查地址和类型。")
        case .notFound: return L("找不到此内容。")
        // Alist 这类连着输错几次就把这个网络锁几分钟
        case .server(429): return L("尝试次数过多。请过几分钟再试。")
        case .server, .badResponse: return L("服务器暂时不可用。请稍后再试。")
        case .unsupported(ExternalDisc.locked): return L("这张光盘有加密，无法播放。")
        case .unsupported: return L("此设备不支持这部影片的格式。")
        case .denied: return L("服务器拒绝了此账户登录。账户可能已停用、被暂时锁定，或不允许在此设备上使用。")
        case .blocked: return L("服务器拒绝了连接。它可能只允许指定的 App。请联系服务器的管理员，允许「Cuven max」连接。")
        case .challenged: return L("此服务器开启了人机验证，暂时无法连接。")
        case .refused: return L("服务器不允许此账户播放。请联系服务器的管理员。")
        case .noDownload: return L("此服务器不允许下载。")
        case .limited: return L("服务器现在不允许此账户播放。可能已达到同时播放的上限，或不在允许的时间内。")
        case .noStream: return L("服务器上没有可播放的版本。请稍后再试。")
        case .moved: return L("服务器的地址已变更。请确认新地址后重新连接。")
        case .lent(let expired): return expired ? L("这个分享已过期。请对方再发一次。") : L("对方已停止分享这部影片。")
        case .away: return L("不在家时观看，需要服务器的主人或你自己有 Plex 订阅。在家里的网络中可以直接播放。")
        case .ended(let why): return why.isEmpty ? L("服务器的主人停止了播放。") : why
        case .unplugged: return L("找不到这个文件夹。请确认硬盘或共享已连接；如果它被移动或删除了，请重新选取。")
        case .unpicked: return L("无法再访问这个文件夹。请重新选取。")
        case .removed: return L("此影片已不在文件夹中。")
        case .fetching: return L("这部影片还没有下载到此设备。请检查网络连接后重试。")
        case .cancelled: return ""
        }
    }

    /// 放片时说的：连着的那台服务器的口令变了，要去设置里改
    var playbackMessage: String {
        switch self {
        case .signIn, .untrusted, .denied, .moved: return L("无法登录服务器。请在「Cuven Smart Library」中重新登录。")
        case .unreachable: return L("无法连接服务器。请检查网络连接后重试。")
        case .notFound: return L("此影片已从服务器移除。")
        case .unplugged: return L("找不到影片所在的文件夹。请确认硬盘或共享已连接。")
        case .unpicked: return L("无法再访问影片所在的文件夹。请在「Cuven Smart Library」中重新选取。")
        default: return message
        }
    }

    /// 服务器名单里那一行说的（只有几个字）
    var brief: String {
        if case .moved = self { return L("服务器的地址已变更") }
        if self == .unplugged { return L("未连接") }
        if self == .unpicked { return L("需要重新选取") }
        return needsSignIn ? L("需要重新登录") : self == .unreachable ? L("无法连接") : L("无法更新")
    }

    /// 口令、证书的事：要人重新登录一次。登录以后别的请求回的 403 不算：多半是防火墙拦了一下，过一会儿就好
    var needsSignIn: Bool {
        switch self {
        case .signIn, .denied, .untrusted, .moved, .unpicked: return true
        default: return false
        }
    }

    /// 再试也没用、要人动手的（放片时直接说，不自动重连）
    var isFinal: Bool {
        switch self {
        case .badAddress, .localNetworkDenied, .untrusted, .signIn, .denied, .forbidden, .blocked, .challenged, .notServer, .notFound, .unsupported, .refused, .noDownload, .limited, .noStream, .moved, .lent, .away, .ended, .unplugged, .unpicked, .removed, .fetching: return true
        case .unreachable, .server, .badResponse, .cancelled: return false
        }
    }
}

/// 播放器菜单里音轨、字幕的名字。规矩和片库的影片一样（Stream_v25.js 的 hlsAudioLabel / hlsLangName）：
/// 文件里起过名字的用它自己的，没有就用语言；后面只加几声道和全景声，不写编码名。
/// 先拼成中文再过一遍 L10n.t：文件自己起的名字查不到表，原样留着
enum ExternalTrackName {
    static func audio(_ a: RemuxIndex.Audio) -> String {
        let own = a.name.trimmingCharacters(in: .whitespaces)
        var s = own.isEmpty ? language(a.lang) : own
        if own.isEmpty || !hasSpec(own) {
            s += " · " + channels(a.channels)
            if a.joc != nil, a.mode == .copy { s += " · 杜比全景声" }
        }
        // 「评论」两个字不能翻没了：自动挑音轨靠它跳过解说（TrackPrefs.isSideTrack，英文认 comment）
        if a.commentary, !isCommentary(s) { s += "（评论音轨）" }
        return L10n.t(s)
    }

    /// 服务器说的一条音轨（请它转码时列在菜单里的）
    static func sound(_ s: ExternalStreamSound) -> String {
        let own = s.name?.trimmingCharacters(in: .whitespaces) ?? ""
        var out = own.isEmpty ? language(s.lang ?? "und") : own
        if let n = s.channels, n > 0, own.isEmpty || !hasSpec(own) { out += " · " + channels(n) }
        return L10n.t(out)
    }

    static func subtitle(_ name: String, lang: String?, forced: Bool) -> String {
        let own = name.trimmingCharacters(in: .whitespaces)
        var s = own.isEmpty ? language(lang ?? "und") : own
        if forced, !s.contains("强制"), !s.localizedCaseInsensitiveContains("forced") { s += "（强制）" }
        return L10n.t(s)
    }

    /// 语言的名字：跟着界面语言
    static func language(_ tag: String) -> String {
        let t = tag.replacingOccurrences(of: "_", with: "-").lowercased()
        switch t {
        case "", "und", "zxx", "mul", "mis": return L("未知语言")
        case "zh", "chi", "zho", "cmn": return L("中文")
        case "yue", "zh-yue": return L("粤语")
        default: break
        }
        if t.hasPrefix("zh-hans") || t == "zh-cn" || t == "zh-sg" { return L("简体中文") }
        if t.hasPrefix("zh-hant") || t == "zh-tw" || t == "zh-hk" || t == "zh-mo" { return L("繁体中文") }
        let base = t.split(separator: "-").first.map(String.init) ?? t
        return L10n.locale.localizedString(forLanguageCode: base) ?? tag
    }

    private static func channels(_ n: Int) -> String {
        switch n {
        case 8: return "7.1"
        case 6: return "5.1"
        case 2: return "立体声"
        case 1: return "单声道"
        default: return "\(n)ch"
        }
    }

    private static func isCommentary(_ s: String) -> Bool {
        s.contains("评论") || s.contains("解说") || s.localizedCaseInsensitiveContains("comment")
    }

    /// 自己起的名字里已经写着规格了
    private static func hasSpec(_ s: String) -> Bool {
        s.range(of: "(dd|ac-?3|dolby|aac|flac|alac|atmos|truehd|dts|pcm|opus|vorbis|mp3|[257]\\.1|stereo|立体声|单声道|全景声)",
                options: [.regularExpression, .caseInsensitive]) != nil
    }
}

/// 一段文字是哪种语言。外挂字幕的文件名里常常不写；只分得出看字就知道的几种，别的回 nil
enum ExternalTongue {
    /// 名字里写着一条里有两种语言：「中英双语」「简体&英文」「简体中文 + English」
    static func isDual(_ name: String) -> Bool {
        let n = name.lowercased()
        if ["双语", "雙語", "简英", "簡英", "繁英", "中英", "bilingual"].contains(where: { n.contains($0) }) { return true }
        let two = n.split(whereSeparator: { "&＆+/".contains($0) })
        guard two.count > 1 else { return false }
        func chinese(_ s: Substring) -> Bool { ["中文", "简", "簡", "繁", "粤", "粵", "chs", "cht", "chinese", "cantonese"].contains { s.contains($0) } }
        // 「简体 / 繁体」写的是同一种语言的两种字，不算
        return two.contains(where: chinese) && !two.allSatisfy(chinese)
    }

    static func guess(_ text: String) -> String? {
        var han = 0, kana = 0, hangul = 0, cyrillic = 0, thai = 0, arabic = 0, latin = 0, hans = 0, hant = 0
        for u in text.unicodeScalars {
            switch u.value {
            case 0x3041...0x30FF: kana += 1
            case 0xAC00...0xD7A3: hangul += 1
            case 0x3400...0x4DBF, 0x4E00...0x9FFF:
                han += 1
                if simplified.contains(u) { hans += 1 } else if traditional.contains(u) { hant += 1 }
            case 0x0400...0x04FF: cyrillic += 1
            case 0x0E00...0x0E7F: thai += 1
            case 0x0600...0x06FF: arabic += 1
            case 0x41...0x5A, 0x61...0x7A, 0xC0...0x24F: latin += 1
            default: break
            }
        }
        // 双语字幕里拉丁字母的个数总是多得多：四个字母算一个字
        let words = latin / 4, all = han + kana + hangul + cyrillic + thai + arabic + words
        guard all >= 20 else { return nil }
        if kana * 5 > han + kana, kana * 10 > all { return "ja" }
        if hangul * 5 > all { return "ko" }
        if han * 7 > all { return hans == hant ? "zh" : hans > hant ? "zh-Hans" : "zh-Hant" }
        if cyrillic * 2 > all { return "ru" }
        if thai * 2 > all { return "th" }
        if arabic * 2 > all { return "ar" }
        return nil
    }

    /// 只在一边用的常用字（两边都有的「后」「里」「只」不算）
    private static let simplified = Set("这们为说时对过还会来没问东两个边给让从关头间体见现经听认识长车马风无谁该钱应样点声话讲谢请觉欢爱动开发当进远运连选师员电书画乐学门战军国将写带请谈计设记许论证语误课谁调".unicodeScalars)
    private static let traditional = Set("這們為說時對過還會來沒問東兩個邊給讓從關頭間體見現經聽認識長車馬風無誰該錢應樣點聲話講謝請覺歡愛動開發當進遠運連選師員電書畫樂學門戰軍國將寫帶談計設記許論證語誤課調".unicodeScalars)
}
