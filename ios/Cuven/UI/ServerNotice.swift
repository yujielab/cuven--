import CryptoKit
import SwiftUI
import UIKit

/// 连上某几台第三方服务器时说明一次（用户要求 2026-12-23）：它不是 Cuven 的，用的是经过改造、来自早期库泄露的 Cuven 资产；
/// Cuven Max 已换成自己迭代的正确版本处理影片和字幕。
/// 只能靠名字认，名字谁都能起：名字不写进公开仓库，只比对指纹，每台只说一次。
@MainActor
enum ServerNotice {
    /// 名字有几个字 → 指纹
    nonisolated private static let marks: [Int: Set<String>] = [8: ["ea2cb1d5ba0b7818"], 3: ["6d15b0dcb5c65609"], 2: ["5d60f2bb34fb8280"]]
    private static let key = "cuven.server.notice"

    private static var told: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: key) ?? []) }
        set { UserDefaults.standard.set(newValue.sorted(), forKey: key) }
    }

    /// 名字里带着那几个名字中的一个。大小写、全角半角、空格不管
    nonisolated static func matches(_ name: String) -> Bool {
        let s = Array(name.precomposedStringWithCompatibilityMapping.lowercased().filter { !$0.isWhitespace }.prefix(80))
        return marks.contains { n, all in
            s.count >= n && (0...(s.count - n)).contains { i in
                all.contains(SHA256.hash(data: Data(("cuven.server.notice|" + String(s[i..<(i + n)])).utf8)).prefix(8).map { String(format: "%02x", $0) }.joined())
            }
        }
    }

    /// 刚加进来、打开它的页面时看一眼，每台只说一次。上面正盖着别的（添加的那一页还没收起来、数据单子开着）：等它走了再说
    static func check(_ id: String) {
        guard let s = ExternalStore.shared.server(id), s.kind.isMediaServer, !told.contains(id), matches(s.name) else { return }
        Task {
            for _ in 0..<20 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !told.contains(id), ExternalStore.shared.server(id) != nil else { return }
                guard let top = UIApplication.topViewController(), !(top is UIAlertController), !(top is UIHostingController<CloudDataSheet>),
                      !top.isBeingPresented, !top.isBeingDismissed, top.transitionCoordinator == nil, top.viewIfLoaded?.window != nil else { continue }
                told.insert(id)
                let text = [L("这台服务器由第三方运营，与 Cuven 无关。它在用经过改造的 Cuven 资产（Private 流媒体传输协议），来自 Cuven 早期的一次库泄露，Cuven 没有授权。"),
                            L("那个泄露版本有不少没修好的毛病，比如字幕乱码、颜色不正确。对方就算用 AI 字幕或第三方开源方案盖一盖，底子仍是未经授权的盗用。"),
                            L("在 Cuven Max 里，这些都已换成 Cuven 迭代过数以万计次的正确版本：影片由 Cuven 自己的引擎播放，呈现正确的色彩和声音；字幕由 Cuven 处理，避免乱码。神经关键帧等扩展功能照常可用。")]
                let a = UIAlertController(title: L("第三方服务器"), message: text.joined(separator: "\n\n"), preferredStyle: .alert)
                a.addAction(UIAlertAction(title: L("好"), style: .default))
                top.present(a, animated: true)
                return
            }
        }
    }
}
