import Foundation
import UserNotifications

// MARK: - 重签的签名什么时候到期
//
// 有两种人：从下载页拿没签名的安装包、用自己的 Apple ID 重签的（免费 Apple ID 的签名 7 天就过期），和由 Cuven 代签的（到期前 Cuven 重签好发邮件）。
// 过期以后 App 都打不开，以前要到打不开的那一刻才知道。App 分不出是谁签的，所以那句话两种人都说到。到期的时刻就写在包里的 embedded.mobileprovision 里：
// 最后 48 小时「我的」页最上面说一行；前一天另发一条本机通知，App 每次打开按这份签名重排，重签过了旧的那条跟着换掉。
// 没有这份文件（模拟器、没重签过）就什么都不出现；AltStore / SideStore 装的也不出现（见 selfRenewing）。

enum SignatureExpiry {
    /// 「我的」页从到期前多久开始说
    static let window: TimeInterval = 48 * 3600
    /// 通知提前多久
    static let lead: TimeInterval = 24 * 3600
    static let noticeID = "signature-expiry"

    /// 这次装进来的签名什么时候到期；nil：没有到期这回事，或者说不准
    static let end: Date? = selfRenewing(Bundle.main.infoDictionary ?? [:]) ? nil : SignedEntitlements.expiration()

    /// AltStore / SideStore 装的：它们自己续签，快到期时自己提醒。续签只换手机里登记的描述文件、不动包，
    /// 包里写的还是第一次装的日期，照着说就是误报。认法：它们会给 App 加一个 altstore-… / sidestore-… 的链接
    static func selfRenewing(_ info: [String: Any]) -> Bool {
        if info["ALTBundleIdentifier"] != nil { return true }
        let types = info["CFBundleURLTypes"] as? [[String: Any]] ?? []
        let schemes = types.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
        return schemes.contains { $0.hasPrefix("altstore-") || $0.hasPrefix("sidestore-") }
    }

    /// 「我的」页要不要说：只在最后 48 小时。日期过了 App 却还开得了，说明已经续过，也不说
    static func soon(_ end: Date? = SignatureExpiry.end, now: Date = Date()) -> Date? {
        guard let end, end > now, end.timeIntervalSince(now) <= window else { return nil }
        return end
    }

    /// 「我的」页那一行的说明
    static func text(_ end: Date) -> String {
        L("\(day(end)) \(time(end)) 以后打不开。我们替你签的，会重签好发邮件给你；自己签名的，请在那之前重签。")
    }

    /// App 每次打开时叫一次（RootView）：按现在这份签名重排那一条通知。
    /// 不为它单独要通知权限：没给过权限的，还有「我的」页那一行
    static func remind(_ end: Date? = SignatureExpiry.end, now: Date = Date()) {
        let center = UNUserNotificationCenter.current()
        let wait = (end?.timeIntervalSince(now) ?? 0) - lead
        guard let end, wait > 0 else {
            center.removePendingNotificationRequests(withIdentifiers: [noticeID])
            return
        }
        let c = UNMutableNotificationContent()
        c.title = L("App 签名即将到期")
        // 重签完还没打开过 App 的，旧的那条还排着：所以多说半句
        c.body = L("\(day(end)) \(time(end)) 以后打不开。我们替你签的，会重签好发邮件给你；自己签名的，请在那之前重签。已经换过新的，不用管。")
        c.sound = .default
        c.threadIdentifier = noticeID
        // 编号固定：再排一次就是把上一条换掉，不会攒成几条
        center.add(UNNotificationRequest(identifier: noticeID, content: c, trigger: UNTimeIntervalNotificationTrigger(timeInterval: wait, repeats: false)))
    }

    private static func day(_ d: Date) -> String { L10n.monthDay(d) }
    private static func time(_ d: Date) -> String { d.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(L10n.locale)) }
}
