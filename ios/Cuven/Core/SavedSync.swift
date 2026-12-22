import Foundation
import UIKit

// 直播、短剧的「收藏」「看过」怎么和云端那一份对齐（集合 live、shorts；片单和播放进度走 CloudSync，不在这里）。
//
// 以前改完 2 秒就把本机这一份整份盖上云端，拉的时候谁的时间新就整份换成谁的：两台设备轮着用，一阵没刷新过的那台点开一个台，
// 另一台刚收藏的、刚看到第几集就从云端没了，那台下次刷新时本机的也没了，找不回来。
// 现在每次都先拿云端那一份，和本机的三方合并（底 = 上次对齐时的样子，存在本机），带着版本写；写的时候别处刚好也写了（409），
// 就拿那一份再合一次。拿不到云端那一份就不写：改的都还在本机，下次（再改、回到页面、回到前台）接着合。
// 云端的格式没变，旧版 App 照样读得了。

/// 要对齐的那一份（LiveStore、ShortsStore）
@MainActor
protocol SavedLists: AnyObject {
    /// 本机这一份是谁的（账户编号）
    var owner: String? { get }
    /// 开通了的才去对
    var syncs: Bool { get }
    /// 拿到了云端那一份（nil：云端还没有）：和本机的合起来。返回要写上去的；两边已经一样是 nil。读不懂就抛出去，不动它
    func merge(cloud: Data?) throws -> Data?
    /// 刚才合出来的那一份写上去了
    func mergeSaved()
}

@MainActor
final class SavedSync {
    private let name: String
    weak var list: (any SavedLists)?
    private var timer: Task<Void, Never>?
    /// 正在对。一次只做一件：正在对的时候又改了、又有人叫，做完再来一遍
    private var running: Task<Void, Never>?
    private var again = false
    /// 上次对好是什么时候（没对成的不算）
    private var settledAt = Date.distantPast

    init(_ name: String) {
        self.name = name
        // 一直开着的设备（iPad 停在主页好几天）：回到前台也对一次，看到的是别的设备改过的
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    /// 本机改了：2 秒没再改才去对（连着改只对一次）
    func touch() {
        timer?.cancel()
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            // 另开一个任务去做：接着改会取消这个定时，不能把写到一半的也取消了
            // （云端其实写上了、这边不知道，刚取消的收藏会被当成别处新加的又放回来）
            self?.run()
        }
    }

    /// 离上次对好超过一分钟就再对一次（回到前台、回到有直播 / 短剧的页面）；上次没对成的也在这时补上
    func refresh() {
        guard list?.syncs == true, Date().timeIntervalSince(settledAt) > 60 else { return }
        run()
    }

    /// 现在就对。返回的任务做完就是对完了（没对成也算完）
    @discardableResult
    func run() -> Task<Void, Never> {
        again = true
        if let running { return running }
        let t = Task {
            while again {
                again = false
                await once()
            }
            running = nil
        }
        running = t
        return t
    }

    private func once() async {
        // 手里这份不是现在登录的这个人的（被踢下线后换个人登录，还没来得及换过来）：不拿也不写，不然会写进别人的账户
        guard let list, let who = list.owner, TokenBroker.stored()?.userId == who else { return }
        // 等的时候也可能换了人：每等一次再看一眼，换了这一轮就作废
        func stillMine() -> Bool { list.owner == who && TokenBroker.stored()?.userId == who }
        guard case .success(var doc) = await CloudData.get(name), stillMine() else { return }
        // 别处一直在写：合几次还不行就先放着，下次再合
        for _ in 0..<4 {
            guard let body = try? list.merge(cloud: doc.value) else {
                settledAt = Date()
                return
            }
            let base = doc.version.map { CloudData.Base.version($0) } ?? .absent
            let result = await CloudData.put(name, raw: body, base: base)
            guard stillMine() else { return }
            switch result {
            case .saved:
                list.mergeSaved()
                settledAt = Date()
                return
            case .conflict(let now):
                doc = now
            case .failed:
                return
            }
        }
    }
}

/// 只有先后、没有时间的一串编号（收藏、最近看过；新的在前）怎么合
enum SavedMerge {
    /// 两边各改了一点，合成一份：哪边新加的都留下（这台的在前），哪边拿掉的都不留——除非另一边在那之后又把它放到了最前面。
    /// 没有底（第一次对、旧版升上来的、换过账户）：不知道谁拿掉过什么，两边都留，改得晚的那份在前（newer：本机的晚）
    static func ids(_ mine: [String], base: [String]?, cloud: [String], newer: Bool) -> [String] {
        guard let base else {
            let (a, b) = newer ? (mine, cloud) : (cloud, mine)
            return a + b.filter { !a.contains($0) }
        }
        let fresh = front(mine, since: base)
        let gone = Set(base).subtracting(mine).subtracting(front(cloud, since: base))
        return fresh + cloud.filter { !fresh.contains($0) && !gone.contains($0) }
    }

    /// 和底比，被放到最前面的那几个（新加的、又看了一遍的）：去掉它们，剩下的就是底里还在的、先后没变
    static func front(_ list: [String], since base: [String]) -> [String] {
        let here = Set(list)
        let old = base.filter { here.contains($0) }
        var moved = Set<String>()
        for (k, id) in list.enumerated() {
            if list.dropFirst(k).elementsEqual(old.filter { !moved.contains($0) }) { return Array(list.prefix(k)) }
            moved.insert(id)
        }
        return list
    }
}
