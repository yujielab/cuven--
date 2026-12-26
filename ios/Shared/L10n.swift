import Foundation
import Observation
import SwiftUI

// MARK: - 界面语言（App 里就能换：跟随系统 / 简体中文 / English）
//
// 用户要求（2026-12-21）：「允许 APP 内切换语言，完善英文体验」。
//
// 做法：源码里的界面文案照旧写中文，外面包一层 L("…")；英文在 Shared/L10n/L10n.en.json 里，用中文原文当键。
//   · L("继续观看")                     → 中文时原样返回；英文时查表「继续观看」
//   · L("共 \(n) 集")                   → 键是「共 %@ 集」（插值的位置一律写成 %@，不分类型）；英文那一句里 %@ 按顺序填，
//                                         要换顺序写 %1$@、%2$@；单复数写 {episode|episodes}（看它前面刚填进去的那个数是不是 1，
//                                         要指定第几个数写 {2:season|seasons}）
//   · L("关闭", "off")                  → 同一句中文在不同地方要译成不同的英文时带上语境，表里的键是「关闭##off」（没有就退回「关闭」）
//   · L10n.t(x)                         → 运行时才知道的那句（服务器给的类型名、存成数据的中文值）：表里有就换成英文，没有原样返回
//   · L10n.isEnglish / L10n.locale      → 选字段（英文片名）、给格式器用
// 不走系统的 Localizable.strings：SwiftUI 的 Text("…") 只有一部分会自己去查表，换语言要重启才全；自己查表，换了马上全都是新的。
//
// 换语言马上生效：L() 每次都读一下 L10nSignal.revision（@Observable），所以 body 里用过 L() 的视图在换语言时自己重画，
// 不用整个界面重建（停在哪一页还在哪一页）。存在别处的字符串（存进 @State 的、模型里算好放着的）不会跟着变：
// 那种要么改成用的时候再算，要么听 L10n.didChange 重算。
//
// 系统自己的那些界面（播放器的音轨 / 字幕菜单、系统弹窗的按钮、文本框的菜单）不归这里管，它们按「这个 App 的语言」走：
// 选了语言就写进这个 App 的 AppleLanguages（和系统「设置 › Cuven › 语言」是同一个地方），下次启动生效。
//
// 小组件是另一个进程，读不到 App 的设置：App 把当前语言写进共享的 shelf.json（WidgetShelf.lang），小组件照着来（L10n.adopt）。

/// 用户选的界面语言
enum AppLanguage: String, CaseIterable, Identifiable, Sendable {
    /// 跟随系统（系统里排在前面的是中文就是中文，否则英文）
    case system
    case chinese = "zh-Hans"
    case english = "en"

    var id: String { rawValue }

    /// 菜单里的名字：语言名用它自己的语言写，换到哪种语言都认得出
    var title: String {
        switch self {
        case .system: return L("跟随系统")
        case .chinese: return "简体中文"
        case .english: return "English"
        }
    }
}

/// L("…") 的参数：记下字面量原文（查表的键）和插值算出来的值
struct L10nKey: ExpressibleByStringInterpolation, Sendable {
    /// 查表的键：字面量原文，插值的位置是 %@
    let key: String
    /// 插值的值，按出现的顺序
    let args: [String]
    /// 中文原文（插值已经填好）
    let plain: String

    init(stringLiteral value: String) {
        key = value
        args = []
        plain = value
    }

    init(stringInterpolation i: StringInterpolation) {
        key = i.key
        args = i.args
        plain = i.plain
    }

    struct StringInterpolation: StringInterpolationProtocol {
        var key = ""
        var plain = ""
        var args: [String] = []

        init(literalCapacity: Int, interpolationCount: Int) {
            key.reserveCapacity(literalCapacity + interpolationCount * 2)
            plain.reserveCapacity(literalCapacity + interpolationCount * 8)
            args.reserveCapacity(interpolationCount)
        }

        mutating func appendLiteral(_ literal: String) {
            key += literal
            plain += literal
        }

        /// 和普通字符串插值一样的写法、一样的结果（String(describing:)）
        mutating func appendInterpolation<T>(_ value: T) {
            let s = String(describing: value)
            key += "%@"
            plain += s
            args.append(s)
        }
    }
}

/// 界面上的一句话：中文原样返回，英文查表（见文件开头）
func L(_ key: L10nKey) -> String {
    L10n.resolve(key, context: nil)
}

/// 同一句中文在这里要译成另一种英文时，带上语境（表里的键是「原文##语境」）
func L(_ key: L10nKey, _ context: String) -> String {
    L10n.resolve(key, context: context)
}

/// L10n.t 收的两种：String 和 String?（nil 还是 nil）。
/// 不写成两个同名的函数：把 String 的结果赋给 String? 的属性（@State 这种）时两个都对得上，编译器分不出来（ambiguous use of 't'）
protocol L10nText {
    /// 里面那句话过一下 change；没有（nil）就原样
    func l10nMap(_ change: (String) -> String) -> Self
}

extension String: L10nText {
    func l10nMap(_ change: (String) -> String) -> String { change(self) }
}

extension Optional: L10nText where Wrapped == String {
    func l10nMap(_ change: (String) -> String) -> String? { map(change) }
}

/// 换语言时变一下：body 里用过 L() 的视图跟着重画。只在主线程上改
@Observable
final class L10nSignal: @unchecked Sendable {
    static let shared = L10nSignal()
    var revision = 0
}

enum L10n {
    /// 存用户选的那一项（AppLanguage 的 rawValue）
    static let choiceKey = "cuven_app_language"
    /// 换了语言（主线程上发）：模型里算好放着的字符串听这个重算
    static let didChange = Notification.Name("CuvenLanguageDidChange")

    private struct State {
        var choice: AppLanguage
        var english: Bool
        /// 英文表；中文时是空的
        var table: [String: String]
        var locale: Locale
    }

    /// L() 在哪个线程上都可能被叫到：读写都上锁
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _state: State = boot()
    /// 读过一次的英文表留着：来回切换不重读文件
    nonisolated(unsafe) private static var cachedTable: [String: String]?
    private static let tableLock = NSLock()

    private static var state: State {
        lock.lock()
        defer { lock.unlock() }
        return _state
    }

    /// 在视图的 body 里读到这里，换语言时那个视图就会重画
    private static func touch() {
        if Thread.isMainThread { _ = L10nSignal.shared.revision }
    }

    // MARK: 读

    /// 用户选的那一项（跟随系统 / 简体中文 / English）
    static var choice: AppLanguage {
        touch()
        return state.choice
    }

    /// 现在界面是不是英文
    static var isEnglish: Bool {
        touch()
        return state.english
    }

    /// 现在界面语言的代码："en" 或 "zh-Hans"
    static var code: String { isEnglish ? "en" : "zh-Hans" }

    /// 排日期、数字、地区名用的 Locale：语言是界面语言，地区、12 / 24 小时制这些照系统的
    static var locale: Locale {
        touch()
        return state.locale
    }

    /// 运行时才知道的那句（服务器给的类型名、存成数据的中文值）：英文表里有就换成英文，没有原样返回。
    /// 整句查不到时再试两样：用「 · 」连起来的几段一段一段查（「第 5 集 · 别回头」→ "Episode 5 · 别回头"）；
    /// 带数字的把数字换成 %@ 再查（「第 5 集」→ 键「第 %@ 集」→ "Episode 5"）。
    /// 所以存下来的、发给别人的那些（观看记录的副标题、一起看的片名下面那一行）照旧写中文，显示的地方过一下这里。
    /// 按日期播的剧存的是「2024-05-06 · 名字」：两种语言都在这儿换成给人看的写法。
    /// String 和 String? 都收（nil 还是 nil），给什么类型还什么类型
    static func t<T: L10nText>(_ s: T) -> T {
        touch()
        let st = state
        return s.l10nMap { x in
            if let (date, rest) = dated(x) { return date + (st.english ? translate(rest, st.table) : rest) }
            return st.english ? translate(x, st.table) : x
        }
    }

    /// 开头是「2024-05-06」的：日期和后面那一截
    private static func dated(_ s: String) -> (date: String, rest: String)? {
        let head = Array(s.utf8.prefix(10))
        guard head.count == 10, head[4] == 0x2D, head[7] == 0x2D else { return nil }
        let n = [0..<4, 5..<7, 8..<10].map { r in head[r].reduce(0) { a, c in a < 0 || c < 48 || c > 57 ? -1 : a * 10 + Int(c) - 48 } }
        guard n[0] > 0, (1...12).contains(n[1]), (1...31).contains(n[2]) else { return nil }
        let rest = String(s.dropFirst(10))
        return rest.isEmpty || rest.hasPrefix(" · ") ? (yearMonthDay(n[0], n[1], n[2]), rest) : nil
    }

    private static func translate(_ s: String, _ table: [String: String]) -> String {
        if let v = table[s] { return v }
        if s.contains(" · ") {
            return s.components(separatedBy: " · ").map { translate($0, table) }.joined(separator: " · ")
        }
        // 数字换成 %@ 当键；键里除了占位符还得有别的字（光是一个年份「2026」不算）
        var key = ""
        var args: [String] = []
        var digits = ""
        for c in s {
            if c.isASCII, c.isNumber {
                digits.append(c)
            } else {
                if !digits.isEmpty { key += "%@"; args.append(digits); digits = "" }
                key.append(c)
            }
        }
        if !digits.isEmpty { key += "%@"; args.append(digits) }
        if !args.isEmpty, key != "%@", let template = table[key] { return format(template, args) }
        // 末尾带括号的（服务器给音轨、字幕起的名字：「简体中文（粤语）」「5.1（评论音轨）」「简体中文 (2)」）：括号外、括号里各查各的。
        // 两边都查不到就原样返回（片源自己起的名字不动）
        if let last = s.last, last == "）" || last == ")",
           let open = s.lastIndex(of: last == "）" ? "（" : "("), open > s.startIndex {
            let head = s[..<open].trimmingCharacters(in: .whitespaces)
            let inner = String(s[s.index(after: open)..<s.index(before: s.endIndex)])
            let h = translate(head, table), i = translate(inner, table)
            if !head.isEmpty, h != head || i != inner { return "\(h) (\(i))" }
        }
        return s
    }

    /// 中文、英文各有一份数据时挑一份（片名：中文名 / 英文名）
    static func pick<T>(zh: @autoclosure () -> T, en: @autoclosure () -> T) -> T {
        isEnglish ? en() : zh()
    }

    // MARK: 日期（英文的月份是名字、日和月谁在前看地区，套不进一句模板，单独给）

    /// 「3 月 5 日」/ "Mar 5"（地区是英国、中国这些时是 "5 Mar"，和系统自己排的一样）
    static func monthDay(_ month: Int, _ day: Int) -> String {
        guard isEnglish, let s = englishDate(year: nil, month: month, day: day) else { return "\(month) 月 \(day) 日" }
        return s
    }

    /// 「1990 年 3 月 5 日」/ "Mar 5, 1990"（或 "5 Mar 1990"）
    static func yearMonthDay(_ year: Int, _ month: Int, _ day: Int) -> String {
        guard isEnglish, let s = englishDate(year: year, month: month, day: day) else { return "\(year) 年 \(month) 月 \(day) 日" }
        return s
    }

    /// 「2023 年 4 月」/ "Apr 2023"
    static func yearMonth(_ year: Int, _ month: Int) -> String {
        guard isEnglish, let s = englishDate(year: year, month: month, day: nil) else { return "\(year) 年 \(month) 月" }
        return s
    }

    /// 一个日期按界面语言排成「月 日」（中文：「3 月 5 日」；英文按地区的习惯）
    static func monthDay(_ date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.month, .day], from: date)
        return monthDay(c.month ?? 1, c.day ?? 1)
    }

    /// 英文的日期：月份用缩写，顺序、标点照地区的习惯。按公历排（数字本来就是公历的年月日）
    private static func englishDate(year: Int?, month: Int, day: Int?) -> String? {
        guard (1...12).contains(month), (1...31).contains(day ?? 1), let utc = TimeZone(secondsFromGMT: 0) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        // 没给年份的用闰年：2 月 29 日也排得出来
        guard let date = calendar.date(from: DateComponents(year: year ?? 2000, month: month, day: day ?? 1, hour: 12)) else { return nil }
        let base = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: utc)
        let style = day == nil ? base.year().month(.abbreviated) : year == nil ? base.month(.abbreviated).day() : base.year().month(.abbreviated).day()
        return date.formatted(style)
    }

    static func resolve(_ k: L10nKey, context: String?) -> String {
        touch()
        let st = state
        guard st.english else { return k.plain }
        let template: String
        if let context, let v = st.table[k.key + "##" + context] {
            template = v
        } else if let v = st.table[k.key] {
            template = v
        } else {
            return k.plain
        }
        return k.args.isEmpty ? template : format(template, k.args)
    }

    // MARK: 换

    /// 换语言（主线程上叫：界面上的菜单）：记下来、马上生效，再写进这个 App 的 AppleLanguages 让系统自己的界面下次启动跟上
    static func setChoice(_ new: AppLanguage) {
        let d = UserDefaults.standard
        d.set(new.rawValue, forKey: choiceKey)
        // 先拿掉自己写过的那份，读出系统真正的语言顺序
        d.removeObject(forKey: appleLanguagesKey)
        let system = d.stringArray(forKey: appleLanguagesKey) ?? Locale.preferredLanguages
        let english: Bool
        switch new {
        case .system:
            english = prefersEnglish(system)
        case .chinese, .english:
            english = new == .english
            // 系统里本来就有的那一项（en-GB、zh-Hans-CN）优先，带着地区；没有就写语言本身
            let mine = system.first { english ? isEnglishTag($0) : $0.lowercased().hasPrefix("zh-hans") } ?? new.rawValue
            d.set([mine] + system.filter { $0 != mine }, forKey: appleLanguagesKey)
        }
        apply(choice: new, english: english)
        L10nSignal.shared.revision += 1
        NotificationCenter.default.post(name: didChange, object: nil)
    }

    /// 小组件：照 App 写进共享数据里的语言来（"en" / "zh-Hans"；nil 是老数据，按系统的）
    static func adopt(code: String?) {
        guard let code, !code.isEmpty else { return }
        let english = isEnglishTag(code)
        guard state.english != english else { return }
        apply(choice: english ? .english : .chinese, english: english)
        if Thread.isMainThread { L10nSignal.shared.revision += 1 }
    }

    private static let appleLanguagesKey = "AppleLanguages"

    private static func apply(choice: AppLanguage, english: Bool) {
        let table = english ? loadTable() : [:]
        let new = State(choice: choice, english: english, table: table, locale: makeLocale(english: english))
        lock.lock()
        _state = new
        lock.unlock()
    }

    /// 启动时：读用户选的那一项。选的和系统给这个 App 定的语言对不上，说明后来在系统「设置」里改过这个 App 的语言：跟系统的
    private static func boot() -> State {
        let d = UserDefaults.standard
        var choice = AppLanguage(rawValue: d.string(forKey: choiceKey) ?? "") ?? .system
        let systemEnglish = prefersEnglish(Locale.preferredLanguages)
        if choice != .system, (choice == .english) != systemEnglish {
            choice = .system
            d.set(choice.rawValue, forKey: choiceKey)
        }
        let english = choice == .system ? systemEnglish : choice == .english
        return State(choice: choice, english: english, table: english ? loadTable() : [:], locale: makeLocale(english: english))
    }

    /// 系统语言的顺序里先碰到中文就是中文，先碰到英文就是英文；两样都没有（日语、法语……）用英文
    private static func prefersEnglish(_ languages: [String]) -> Bool {
        for id in languages {
            if isChineseTag(id) { return false }
            if isEnglishTag(id) { return true }
        }
        return true
    }

    private static func isEnglishTag(_ id: String) -> Bool {
        let l = id.lowercased()
        return l == "en" || l.hasPrefix("en-") || l.hasPrefix("en_")
    }

    /// 中文（含粤语、吴语这些按中文读的）
    private static func isChineseTag(_ id: String) -> Bool {
        let l = id.lowercased()
        for p in ["zh", "yue", "wuu", "cmn"] where l == p || l.hasPrefix(p + "-") || l.hasPrefix(p + "_") { return true }
        return false
    }

    private static func makeLocale(english: Bool) -> Locale {
        var c = Locale.Components(locale: Locale.current)
        // 只换语言：地区还是系统的那个（en_CN 这样），日和月谁在前、12 / 24 小时制跟系统自己排的一样
        var language = Locale.Language.Components(identifier: english ? "en" : "zh-Hans")
        language.region = c.languageComponents.region
        c.languageComponents = language
        return Locale(components: c)
    }

    private static func loadTable() -> [String: String] {
        // 小组件里可能两个线程同时来（init 和 getTimeline）：读文件这一段单独上锁
        tableLock.lock()
        defer { tableLock.unlock() }
        if let cachedTable { return cachedTable }
        var table: [String: String] = [:]
        if let url = Bundle.main.url(forResource: "L10n.en", withExtension: "json"),
           let data = try? Data(contentsOf: url),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: String] {
            table = obj
        }
        cachedTable = table
        return table
    }

    // MARK: 填参数

    /// 把参数填进英文那一句：%@ 按顺序，%1$@ 指定第几个；{one|other} 看前面刚填的那个数是不是 1（{2:one|other} 指定第几个）
    static func format(_ template: String, _ args: [String]) -> String {
        let chars = Array(template)
        var out = ""
        out.reserveCapacity(template.utf8.count + args.reduce(0) { $0 + $1.utf8.count })
        /// 下一个按顺序取的参数
        var next = 0
        /// 刚填进去的是第几个
        var last: Int?
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "%" {
                if i + 1 < chars.count, chars[i + 1] == "@" {
                    if next < args.count {
                        out += args[next]
                        last = next
                    }
                    next += 1
                    i += 2
                    continue
                }
                if i + 3 < chars.count, let n = chars[i + 1].wholeNumberValue, n >= 1, chars[i + 2] == "$", chars[i + 3] == "@" {
                    if n - 1 < args.count {
                        out += args[n - 1]
                        last = n - 1
                    }
                    i += 4
                    continue
                }
            } else if c == "{", let close = chars[i...].firstIndex(of: "}") {
                let inner = chars[(i + 1)..<close]
                if let bar = inner.firstIndex(of: "|"), !inner.contains("{") {
                    var one = inner[inner.startIndex..<bar]
                    let other = inner[(bar + 1)...]
                    // 前面刚填的那个数；前面还没有填过，就看后面要填的第一个
                    var index = last ?? next
                    if let colon = one.firstIndex(of: ":"), let n = Int(String(one[one.startIndex..<colon])), n >= 1 {
                        index = n - 1
                        one = one[(colon + 1)...]
                    }
                    let single = index < args.count && isOne(args[index])
                    out += String(single ? one : other)
                    i = close + 1
                    continue
                }
            }
            out.append(c)
            i += 1
        }
        return out
    }

    private static func isOne(_ s: String) -> Bool {
        let t = s.replacingOccurrences(of: ",", with: "").trimmingCharacters(in: .whitespaces)
        guard let d = Double(t) else { return false }
        return d == 1
    }
}

/// 挂在根上：SwiftUI 自己排的日期、数字（Text(date, style:)、列表的排序……）跟着界面语言走
struct L10nEnvironment: ViewModifier {
    func body(content: Content) -> some View {
        content.environment(\.locale, L10n.locale)
    }
}
