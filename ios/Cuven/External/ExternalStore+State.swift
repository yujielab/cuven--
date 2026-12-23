import Foundation

/// 观看状态和服务器互通（Emby / Jellyfin）：看到哪儿、看完没有、收藏
extension ExternalStore {
    /// 没报上去的一次（没网、登录失效、服务器忙）：记着，连上了再补。
    /// path：在看的是哪一份（ext:…）；item：服务器上的条目；position、length：停在第几秒、片长；began：这一次什么时候开始放的
    func owe(_ path: String, item: String, position: Double, length: Double?, began: Date) {}
}
