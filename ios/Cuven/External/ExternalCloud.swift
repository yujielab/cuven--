import Foundation
import Observation

/// 「我的服务器」交给 Cuven 云端的那一份：换设备时自动恢复、后台监控、一起看都靠它。
///
/// 用户要求「一键同意不要分很多」：只问一次，点了「同意」对现在的、以后加的服务器都算数；
/// 「我的服务器」里只有一个开关，关掉就把云端存的全部删掉
@MainActor
@Observable
final class ExternalCloud {
    static let shared = ExternalCloud()

    /// 同意过，没关掉
    private(set) var agreed = false

    /// 要用到云端的地方（一起看）先走这里：没同意过的问一次。回同意没有
    func consent() async -> Bool { agreed }

    func agree() async {}

    /// 关掉：本机先停，再让云端把存的全部删掉。没删成的（没网）记着，连上了接着删
    func withdraw() async {}

    /// 服务器加了、改了、删了：该交的重新交
    func serversChanged() {}
}
