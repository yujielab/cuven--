import Foundation

/// 「全部影片」按年份分节（用户要求「从 2026 年 → 2020 年」）：今年一节一节往下，固定到 2020 年。
/// 跨了年是顶上多一节，底下不少：以前写的是「今年往前数七年」，到 2027 年 1 月 1 日 2020 年那一百来部会整节不见。
/// 2020 年以前的（一年就一两部）合在最后一节「更早」，只有「可立即播放」那一边有
enum FilmYears {
    /// 单独成一节的最早一年
    static let oldest = 2020
    /// 「更早」那一节用的编号（Route.filmYear、分类页都认它）：不是真的年份
    static let earlier = 0
    /// 请求添加的 /app/years 一次最多给几年（服务器的 yearsMax）
    static let perAsk = 8

    /// 公历的今年。不用 Calendar.current：系统日历选了佛历、日本历的手机上那是 2569、令和 8
    static func current(_ now: Date = Date()) -> Int {
        Calendar(identifier: .gregorian).component(.year, from: now)
    }

    /// 要单独成节的年份，新的在前。newest：片库里最新的是哪一年的——明年的片子提前到了，顶上多一节明年
    /// （再往后的年份多半是片名里的数字，不认）
    static func sections(newest: Int? = nil, now: Date = Date()) -> [Int] {
        let this = max(oldest, current(now))
        let top = max(this, min(newest ?? this, this + 1))
        return Array((oldest...top).reversed())
    }

    /// 一次问 /app/years 从哪一年问起：只问最近八年。更早的那几年它不给，滑到那一节再一年一年问（CatalogYears.ensure）
    static func firstAsked(_ years: [Int]) -> Int {
        let top = years.max() ?? oldest
        return max(years.min() ?? oldest, top - perAsk + 1)
    }
}
