import CryptoKit
import Foundation
import Observation
import UIKit
import WidgetKit

// MARK: - 写给小组件（主屏幕小组件和「我的」里的预览）
//
// 用户要求的小组件（Shared/WidgetShelf.swift 写了确认下来的细节）：继续观看的前 6 部（每部剧只算最近那一集），
// 一部没看完的都没有就是最新加入的 6 部（电影、剧集，用户自己服务器上的一起算）。名字、名字下面那一行（和主页继续观看那排同一个说法）、打开详情页的链接，
// 图缩好存成 JPEG（16:9 小图 640 宽；第一部另存一张没有字的大画面 1000 宽），写进 App Group 共享目录，再叫小组件刷新。
// 播放进度、片库、用户自己服务器上的清单一变就排一次（连着变只写最后一次），退到后台马上写；内容没变不写、不叫刷新。

@MainActor
@Observable
final class WidgetExport {
    static let shared = WidgetExport()

    /// 写出去的那一份（「我的」里的预览读它）
    private(set) var shelf: WidgetShelf?
    /// 有能用的 App Group（自己找出来的，重签改过名也认）：主屏幕上的小组件读得到
    let sharedAvailable = !WidgetStore.groupIDs.isEmpty

    @ObservationIgnored private weak var model: AppModel?
    @ObservationIgnored private var pending: Task<Void, Never>?
    /// 正在写。这会儿又变了的：写完再补一次，过多少秒
    @ObservationIgnored private var writing = false
    @ObservationIgnored private var again: Double?
    /// 播放器开着：播放时每 5 秒存一次进度，不用每次都写给小组件（主屏幕上看不到它；以前一部片子要叫醒小组件一百多次，费电）。
    /// 关了播放器再写一次；退到后台照样马上写
    @ObservationIgnored private var playerUp = false
    @ObservationIgnored private var deferred = false
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    private init() {
        shelf = WidgetStore.load()
        let nc = NotificationCenter.default
        observers = [
            nc.addObserver(forName: .cuvenPlayerPresented, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.playerUp = true }
            },
            nc.addObserver(forName: .cuvenPlayerClosed, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.playerUp = false
                    if self.deferred {
                        self.deferred = false
                        self.schedule()
                    }
                }
            },
        ]
    }

    /// App 起来了：记下片库，先写一次
    func attach(_ model: AppModel) {
        self.model = model
        schedule()
    }

    /// 播放进度、片库变了：等一会儿再写（连着变只写最后一次）
    func schedule(after seconds: Double = 2) {
        // 播放器开着：先记着，关了再写（退到后台的 flush 不等）
        if playerUp, seconds > 0 {
            deferred = true
            return
        }
        // 正写着的让它写完：用户自己服务器上的清单一批批并进来时，不能一次次从头下图、一直写不出去
        if writing {
            again = min(again ?? seconds, seconds)
            return
        }
        pending?.cancel()
        pending = Task { [weak self] in
            if seconds > 0 { try? await Task.sleep(for: .seconds(seconds)) }
            guard !Task.isCancelled, let self else { return }
            self.writing = true
            await self.export()
            self.writing = false
            if let s = self.again {
                self.again = nil
                self.schedule(after: s)
            }
        }
    }

    /// 退到后台：马上写（小组件接着显示刚才看到哪）
    func flush() {
        schedule(after: 0)
    }

    /// 小组件上现在那几部的路径。点它打开的链接里只有路径的编号，靠这个认出是哪一部（AppModel.usedPath）
    var paths: [String] { shelf?.items.map { String($0.id.dropFirst(2)) } ?? [] }

    private struct Pick {
        var item: WidgetItem
        var art: URL?
        var hero: URL?
        /// 片名字标（Apple → TMDB 的 logo）
        var logo: URL?
    }

    private func export() async {
        // 每个能用的 App Group 都写一份（重签后 App 和小组件各自签进去的可能不一样）；图先下到第一个，再抄到别的
        let dirs = WidgetStore.writeDirectories
        guard let model, let dir = dirs.first else { return }
        for d in dirs { try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        let (kind, picks) = Self.picks(model)
        // 图这回没取到的（断着网、用户自己的服务器没开着）：上次写过这一部就还用那一张
        let last = Dictionary((shelf?.items ?? []).map { ($0.id, $0) }) { a, _ in a }
        var items: [WidgetItem] = []
        for (i, pick) in picks.enumerated() {
            var item = pick.item
            let old = last[item.id]
            item.image = await Self.store(pick.art, in: dir, width: 640) ?? old?.image
            if i == 0 {
                item.hero = await Self.store(pick.hero ?? pick.art, in: dir, width: 1000) ?? old?.hero
                item.logo = await Self.storeLogo(pick.logo, in: dir) ?? old?.logo
            }
            items.append(item)
        }
        guard !Task.isCancelled else { return }
        let written = dirs.allSatisfy { FileManager.default.fileExists(atPath: $0.appendingPathComponent(WidgetStore.shelfFile).path) }
        // 语言换了也要重写：名字下面那一行是按界面语言写的，小组件自己的字也照 lang 来
        if written, let shelf, shelf.kind == kind, shelf.items == items, shelf.lang == L10n.code { return }
        let next = WidgetShelf(kind: kind, items: items, updated: Date(), lang: L10n.code)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(next) else { return }
        let keep = Set(items.flatMap { [$0.image, $0.hero, $0.logo].compactMap { $0 } })
        for d in dirs {
            if d != dir { Self.copy(keep, from: dir, to: d) }
            try? data.write(to: d.appendingPathComponent(WidgetStore.shelfFile), options: .atomic)
            Self.prune(d, keep: keep)
        }
        shelf = next
        WidgetCenter.shared.reloadTimelines(ofKind: WidgetStore.kind)
    }

    /// 要显示哪几部：继续观看（片库里找得到的），没有就是最新加入。
    /// 没登录时不列继续观看：进度还留在本机（同一个人再登录时要用），以前退出登录、把 iPad 借给别人以后，主屏幕上还是他在看什么、看到哪
    private static func picks(_ model: AppModel) -> (WidgetShelfKind, [Pick]) {
        var out: [Pick] = []
        var seen = Set<String>()
        let signedIn = DemoData.enabled || TokenBroker.stored() != nil
        for e in signedIn ? model.continueWatching : [] {
            guard out.count < 6 else { break }
            let line = PlayerPanelData.remainingLabel(e)
            if let sp = e.seriesPath {
                guard let s = model.season(path: sp), seen.insert("s:" + sp).inserted else { continue }
                let wide = model.seriesWideArt(s)
                // 进度里存的是中文片名：按现在的界面语言现算（AppModel.displayTitle）
                out.append(Pick(item: WidgetItem(id: "s:" + sp, title: model.displayTitle(e), line: line,
                                                 link: DeepLink.series(path: s.path).absoluteString),
                                art: wide.url, hero: wide.url, logo: wide.logo))
            } else if let v = model.video(path: e.path) {
                guard seen.insert("m:" + v.path).inserted else { continue }
                out.append(Pick(item: WidgetItem(id: "m:" + v.path, title: model.displayTitle(e), line: line,
                                                 link: DeepLink.movie(path: v.path, tmdbID: model.meta(v)?.id).absoluteString),
                                art: model.wideArt(v), hero: TMDBImage.url(model.backgroundArtString(v), "w1280"),
                                logo: model.wideLockupArt(v).logo))
            }
        }
        if !out.isEmpty { return (.continueWatching, out) }
        for e in model.newestEntries(6) {
            switch e {
            case .movie(let v):
                out.append(Pick(item: WidgetItem(id: "m:" + v.path, title: model.title(v), line: newLine(model.year(v)),
                                                 link: DeepLink.movie(path: v.path, tmdbID: model.meta(v)?.id).absoluteString),
                                art: model.wideArt(v), hero: TMDBImage.url(model.backgroundArtString(v), "w1280"),
                                logo: model.wideLockupArt(v).logo))
            case .series(let s):
                let wide = model.seriesWideArt(s), m = model.seriesMetas[s.path]
                out.append(Pick(item: WidgetItem(id: "s:" + s.path, title: s.displayTitle(m), line: newLine(Int((s.year ?? m?.year ?? "").prefix(4))),
                                                 link: DeepLink.series(path: s.path).absoluteString),
                                art: wide.url, hero: wide.url, logo: wide.logo))
            }
        }
        return (.newest, out)
    }

    private static func newLine(_ year: Int?) -> String { year.map { L("最新加入 · \($0)") } ?? L("最新加入") }

    /// 哪几台服务器刚才等不到图：到什么时候为止不再向它要
    private static var asleep: [String: Date] = [:]

    /// 一张图的原始字节，和 App 里别的图走同一条路：App 里看过的直接从缓存拿，用户自己服务器上的走它自己的出口（证书是用户认过的）。
    /// 他的服务器没开着时一张要等半分钟，整份就一直写不出去：最多等 6 秒，这一分钟里不再向它要别的
    private static func bytes(_ url: URL) async -> Data? {
        guard ExternalImageTrust.http(for: url) != nil, let host = url.host else { return await ImagePipeline.shared.data(url) }
        if let until = asleep[host], until > Date() { return nil }
        let job = Task { () throws -> Data in
            guard let data = await ImagePipeline.shared.data(url) else { throw URLError(.cannotLoadFromNetwork) }
            return data
        }
        do {
            if let data = try await ExternalStore.first(job, within: 6) { return data }
            if !Task.isCancelled { asleep[host] = Date().addingTimeInterval(60) }
        } catch {}
        return nil
    }

    /// 下载一张图、缩到 width 像素宽、存成 JPEG；同一张图（地址 + 宽）存过就不再下
    private static func store(_ url: URL?, in dir: URL, width: CGFloat) async -> String? {
        guard let url else { return nil }
        let name = "art-" + digest(url.absoluteString + "@\(Int(width))") + ".jpg"
        let file = dir.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: file.path) { return name }
        guard let data = await bytes(url) else { return nil }
        let jpeg = await Task.detached(priority: .utility) { () -> Data? in
            guard let image = UIImage(data: data) else { return nil }
            return WidgetExport.downscale(image, width: width).jpegData(compressionQuality: 0.82)
        }.value
        guard let jpeg, (try? jpeg.write(to: file, options: .atomic)) != nil else { return nil }
        return name
    }

    /// 片名字标：下载、缩到最宽 600 像素，和 App 里的字标同一套明暗判断（LogoTone）——深色的整枚反白、
    /// 黑白混合的只把黑 / 灰墨变白、浅色的不动（压暗的大画面上都看得清，和 App 深色底上的字标一样），
    /// 存成 PNG（留着透明底）；同一个字标存过就不再下。
    /// v2（用户 2026-12-20 截图：《The Last First: Winter K2》的字标在小组件上是黑的）：以前不分明暗整枚反转，
    /// 白色的字标被反成了黑色；文件名换了，旧的那张会被清掉、重新生成
    private static func storeLogo(_ url: URL?, in dir: URL) async -> String? {
        guard let url else { return nil }
        let name = "art-" + digest(url.absoluteString + "@logo600v2") + ".png"
        let file = dir.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: file.path) { return name }
        guard let data = await bytes(url) else { return nil }
        let png = await Task.detached(priority: .utility) { () -> Data? in
            guard let image = UIImage(data: data) else { return nil }
            let small = WidgetExport.downscale(image, width: 600, opaque: false)
            return (LogoHDR.process(small, ink: LogoTone.measure(data), hdr: false) ?? small).pngData()
        }.value
        guard let png, (try? png.write(to: file, options: .atomic)) != nil else { return nil }
        return name
    }

    nonisolated private static func downscale(_ image: UIImage, width: CGFloat, opaque: Bool = true) -> UIImage {
        let pixels = image.size.width * image.scale
        guard pixels > width else { return image }
        let size = CGSize(width: width, height: (image.size.height * image.scale * width / pixels).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = opaque
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }

    nonisolated private static func digest(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).prefix(10).map { String(format: "%02x", $0) }.joined()
    }

    /// 图抄到别的共享目录（那边已经有的不抄）
    private static func copy(_ names: Set<String>, from source: URL, to target: URL) {
        for name in names {
            let to = target.appendingPathComponent(name)
            guard !FileManager.default.fileExists(atPath: to.path) else { continue }
            try? FileManager.default.copyItem(at: source.appendingPathComponent(name), to: to)
        }
    }

    /// 不再用的图删掉
    private static func prune(_ dir: URL, keep: Set<String>) {
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return }
        for f in files where f.hasPrefix("art-") && !keep.contains(f) {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(f))
        }
    }
}
