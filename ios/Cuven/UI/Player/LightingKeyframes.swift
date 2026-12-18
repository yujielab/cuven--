import AVFoundation
import CoreGraphics
import Foundation
import QuartzCore

// MARK: - 倒影光的关键帧（HDR / 杜比视界也跟着画面走）
//
// 用户要求「倒影光想办法在所有的影片格式中都支持和正确显示」。SDR 的片子，光影引擎直接从正在放的那个 item 上取帧
// （VideoFrameProcessor）；HDR / 杜比视界不行：在那个 item 上接视频输出，屏上的画面就被改坏（过曝、发绿发紫），
// 以前只能拿剧照打光，不跟着画面变。
// 这里另开一路，完全不碰正在放的那个 item：
// · 直链的 MP4 / MOV：另开一个 AVURLAsset（同一个地址），AVAssetImageGenerator 解「当前时刻之前最近的关键帧」，
//   只读那一帧的字节（moov 读一次）。
// · MKV 转的 HLS：服务器的 still.mp4?t=（和主列表同一个签名、同一个 dv 参数）从边缘缓存里取出播放器正在放的那一段，
//   找 t 之前最近的关键帧，做成只有这一帧的小 MP4；这里照样交给 AVAssetImageGenerator。缓存里没有（刚起播、刚拖过）
//   就 404，等下一轮。
// · 两路都按 SDR 解（dynamicRangePolicy = .forceSDR）：HDR / 杜比视界 → SDR 的映射交给系统，颜色和屏上看到的一致。
// · 小图（最大 320 × 180）当「剧照」交给光影（按视频帧的方式铺满采样框）；光影引擎自己把前后几张平滑过渡。
// · 什么时候取、什么时候换上：KeyframeScheduler（下面）。提前取、按播放器的时钟准点换，抵消取图和关键帧本身的延迟。

@MainActor
final class LightingKeyframes {
    enum Source: Equatable {
        /// 直链的 MP4 / MOV（服务器 /stream 的地址）
        case file(URL)
        /// MKV 转的 HLS：服务器上的主列表地址（不是本机代理的）
        case hls(master: URL)
    }

    /// 直链那一路的生成器：同一个地址一直用同一个（moov 只读一次）
    private var file: (url: URL, generator: AVAssetImageGenerator)?

    /// 一张关键帧：它在片子里的时刻（秒，和播放器的时钟同一条轴）、解好的小图、服务器给的 ETag（HLS 那一路才有）
    struct Keyframe {
        let time: Double
        let image: CGImage
        let etag: String?
    }

    enum Fetch {
        /// 新的一张
        case frame(Keyframe)
        /// 还是上一张（服务器回 304，或者直链解出来的时刻和上一张一样）：不用换
        case same
        /// 取不到（服务器缓存里还没有这一段、网络、解不了）
        case miss
    }

    /// 取还没下载的 still.mp4：不走磁盘缓存（每个 t 一个地址，缓存了也用不上），超时短一点（取不到就等下一轮）
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.urlCache = nil
        c.timeoutIntervalForRequest = 6
        return URLSession(configuration: c)
    }()

    /// seconds（含）之前最近的关键帧，按 SDR 解成小图。
    /// last：上一张的时刻和 ETag——还是它就回 .same（HLS 那一路带着 If-None-Match 问，服务器回 304，不下载画面）
    func keyframe(_ source: Source, atOrBefore seconds: Double, last: (time: Double, etag: String?)?) async -> Fetch {
        guard seconds.isFinite, seconds >= 0 else { return .miss }
        switch source {
        case .file(let url):
            let gen: AVAssetImageGenerator
            if let file, file.url == url {
                gen = file.generator
            } else {
                gen = Self.generator(AVURLAsset(url: url))
                // 往前找最近的关键帧（只解那一帧，不解它后面依赖它的帧），不往后找
                gen.requestedTimeToleranceBefore = .positiveInfinity
                gen.requestedTimeToleranceAfter = .zero
                file = (url, gen)
            }
            guard let r = try? await gen.image(at: CMTime(seconds: seconds, preferredTimescale: 600)) else { return .miss }
            let t = r.actualTime.seconds
            guard t.isFinite else { return .miss }
            if let last, abs(last.time - t) < 0.001 { return .same }
            return .frame(Keyframe(time: t, image: r.image, etag: nil))
        case .hls(let master):
            guard let url = Self.stillURL(master: master, seconds: seconds) else { return .miss }
            var req = URLRequest(url: url)
            if let etag = last?.etag { req.setValue(etag, forHTTPHeaderField: "If-None-Match") }
            guard let (data, resp) = try? await Self.session.data(for: req),
                  let http = resp as? HTTPURLResponse else { return .miss }
            if http.statusCode == 304 { return .same }
            // 服务器回的是这一帧在片子里的时刻（X-Still-Time）；still.mp4 自己的时间轴从 0 开始，不能拿来对时钟
            guard (200...299).contains(http.statusCode), !data.isEmpty,
                  let t = http.value(forHTTPHeaderField: "X-Still-Time").flatMap(Double.init), t.isFinite else { return .miss }
            let etag = http.value(forHTTPHeaderField: "ETag")
            if let last, abs(last.time - t) < 0.001 { return .same }
            // 解码要一个文件：写进临时目录，解完就删
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("cuven-keyframe-\(UUID().uuidString).mp4")
            defer { try? FileManager.default.removeItem(at: tmp) }
            guard (try? data.write(to: tmp)) != nil else { return .miss }
            let gen = Self.generator(AVURLAsset(url: tmp))
            gen.requestedTimeToleranceBefore = .positiveInfinity
            gen.requestedTimeToleranceAfter = .positiveInfinity
            guard let image = try? await gen.image(at: .zero).image else { return .miss }
            return .frame(Keyframe(time: t, image: image, etag: etag))
        }
    }

    private static func generator(_ asset: AVURLAsset) -> AVAssetImageGenerator {
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 320, height: 180)
        gen.dynamicRangePolicy = .forceSDR
        return gen
    }

    /// 主列表同一层的 still.mp4：签名、dv 参数照抄（索引、分段缓存键和播放器用的那份一样），加上 t
    static func stillURL(master: URL, seconds: Double) -> URL? {
        guard var c = URLComponents(url: master, resolvingAgainstBaseURL: false) else { return nil }
        var parts = c.path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard let last = parts.last, last.hasSuffix(".m3u8") else { return nil }
        parts[parts.count - 1] = "still.mp4"
        c.path = parts.joined(separator: "/")
        var items = (c.queryItems ?? []).filter { $0.name != "t" }
        items.append(URLQueryItem(name: "t", value: String(format: "%.3f", seconds)))
        c.queryItems = items
        return c.url
    }
}

// MARK: - 倒影光抵消延迟：提前取关键帧、按播放器的时钟准点换上
//
// 用户要求「倒影光 使用算法抵消延迟」（真机截图：半折时上半屏已经是亮的雪地，下半屏的光还是上一场的暗灰）。
// 以前每 1.5 秒取一张「当前时刻之前最近的关键帧」，取到、解好才换上：延迟 = 关键帧本身就旧（最多一个 GOP）
// + 最多 1.5 秒的轮询 + 下载、解码（0.2–0.5 秒），常常落后好几秒。现在：
// · 提前取：取的是「现在 + 提前量」那一刻之前最近的关键帧。提前量按量到的取图耗时自己调（耗时 × 2 + 探的间隔，1.5–4 秒）；
//   往前每推进 1 秒探一次。带着上一张的 ETag 问，还是那一张服务器就回 304，不下载画面（比以前每 1.5 秒下一整张还省）。
//   播放器至少往前缓冲 60 秒（Player.swift），这几秒的分段早就在服务器的边缘缓存里，取得到。
// · 准点换：取到的关键帧按它在片子里的时刻排进时间表，每秒约 30 次对一下播放器的时钟，到点就换上——
//   换镜头几乎都落在关键帧上（编码器在切镜头处插关键帧；量过《菜单》：2141 段里只有 42 段在两张关键帧中间切），
//   光和画面同一刻变。再提前 0.05 秒：交上去以后引擎下一帧就分析、切镜头直接换（不再淡入），只差一两帧的显示。
// · 补漏（用户 2026-12-18：还有肉眼可见的延迟）：服务器只回「这一刻之前最近的那一张」，一秒探一次时，
//   一秒里有两张关键帧（快剪，最近的只隔 0.4 秒）前一张就被跳过，光晚一整段才切。往前探到一张新的，
//   就接着探它前一点点，直到回到已经确认过的那一张：中间夹着的都找出来（多一次请求，大多是 304）。
// · 两张关键帧之间：同一个镜头（两张小图差得不多），按播放进度从这一张渐变到下一张（摇镜头、光线慢慢变的时候跟得上）；
//   差得多就是切镜头：停在这一张，到点一下换过去（不提前把下一个镜头的光透出来）。
// · 拖动、跳转（时钟跳了 0.75 秒以上）：时间表清空，马上取一张现在的；停着不探（停在上一张）；卡住缓冲时不算在走。
// · 取不到（刚起播、刚拖过，服务器缓存里还没有）：0.5、1、2 秒后再试，不推进探的位置。

@MainActor
final class KeyframeScheduler {
    private struct Entry {
        let time: Double
        let image: CGImage
        let etag: String?
        /// 8 × 5 的平均色（0…1，RGB）：判断两张是不是同一个镜头
        let thumb: [Float]
    }

    /// 往前每推进这么多秒探一次
    private static let step = 1.0
    /// 比关键帧的时刻提前这么多秒换上：交上去到屏上亮起来还要一两帧（引擎下一帧就分析，切镜头直接换，不再淡入）
    private static let presentAhead = 0.05
    /// 两张小图的平均色差在这以下算同一个镜头（0…1）
    private static let sameShot: Float = 0.085

    private let source: LightingKeyframes.Source
    private let fetcher = LightingKeyframes()
    /// 时间表：按时刻排，第一张是正在用的（更早的已经扔了）
    private var entries: [Entry] = []
    /// 已经探到哪（片子里的秒）：这之前（从正在用的那一张起）的关键帧都在时间表里了
    private var frontier = -Double.infinity
    /// 补漏：往前探到一张新的关键帧，它和 frontier 之间可能还夹着别的。top：那一次探的时刻（补完确认到这里）；
    /// below：这一轮找到的最早的一张（下一次探它前一点点）
    private var backfill: (top: Double, below: Double)?
    /// 取图（下载 + 解码）平均花多久（秒）
    private var latency = 0.5
    private var fetching: Task<Void, Never>?
    /// 取不到：这个时刻（CACurrentMediaTime）之前不再取；连续取不到几次
    private var retryAt: CFTimeInterval = 0
    private var misses = 0
    /// 上一次换上去的是哪一张、渐变到第几档（不重复交同一张）
    private var shown: (time: Double, step: Int)?
    private var lastClock: (time: Double, wall: CFTimeInterval)?

    init(source: LightingKeyframes.Source) {
        self.source = source
    }

    /// 一直跑到任务被取消。clock：播放器现在的时刻和速度（卡住缓冲、停着给 0）；wants：光影现在要不要关键帧；show：换上一张
    func run(clock: () -> (time: Double, rate: Float)?, wants: () -> Bool, show: (CGImage) -> Void) async {
        defer { fetching?.cancel() }
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(33))
            guard !Task.isCancelled, let c = clock(), c.time.isFinite, wants() else { continue }
            let now = CACurrentMediaTime()
            if let lc = lastClock, abs(c.time - (lc.time + (now - lc.wall) * Double(c.rate))) > 0.75 { reset() }
            lastClock = (c.time, now)
            present(at: c.time, show: show)
            if fetching == nil, now >= retryAt { schedule(at: c.time, rate: c.rate) }
        }
    }

    /// 拖动、跳转：时间表作废（光先停在上一张，新的一到就换）
    private func reset() {
        fetching?.cancel()
        fetching = nil
        entries.removeAll()
        frontier = -.infinity
        backfill = nil
        shown = nil
        retryAt = 0
        misses = 0
    }

    /// 该不该取、取哪一刻：手上没有现在用得上的就马上取现在的；在放就往前看
    private func schedule(at t: Double, rate: Float) {
        let target: Double
        /// 拿哪一张问服务器「还是不是它」（还是它就回 304）
        let known: (time: Double, etag: String?)?
        /// 这一次是往前探（探到新的一张要补漏）
        let forward: Bool
        if let b = backfill {
            // 补漏：探上一轮找到的那一张前一点点。拿已经确认过的最后一张问：还是它（服务器回 304），中间就没有别的了
            target = b.below - 0.002
            known = entries.last(where: { $0.time <= frontier + 0.001 }).map { (time: $0.time, etag: $0.etag) }
            forward = false
        } else if !entries.contains(where: { $0.time <= t + Self.presentAhead }) {
            target = t
            known = entries.last.map { (time: $0.time, etag: $0.etag) }
            forward = false
        } else {
            guard rate > 0 else { return }
            let lead = min(4, max(1.5, latency * 2 + Self.step)) * Double(max(rate, 1))
            let L = t + lead
            guard L - frontier >= Self.step else { return }
            target = L
            known = entries.last.map { (time: $0.time, etag: $0.etag) }
            forward = true
        }
        let began = CACurrentMediaTime()
        fetching = Task { [weak self, fetcher, source] in
            let r = await fetcher.keyframe(source, atOrBefore: target, last: known)
            guard !Task.isCancelled, let self else { return }
            self.fetching = nil
            self.landed(r, target: target, forward: forward, cost: CACurrentMediaTime() - began)
        }
    }

    private func landed(_ r: LightingKeyframes.Fetch, target: Double, forward: Bool, cost: Double) {
        switch r {
        case .miss:
            misses += 1
            retryAt = CACurrentMediaTime() + min(2, 0.5 * Double(1 << min(misses - 1, 2)))
        case .same:
            misses = 0
            if let b = backfill {
                // 夹缝里没有别的关键帧：确认到那一次往前探的位置
                frontier = max(frontier, b.top)
                backfill = nil
            } else {
                frontier = max(frontier, target)
            }
        case .frame(let k):
            misses = 0
            latency = latency * 0.7 + min(3, cost) * 0.3
            if !entries.contains(where: { abs($0.time - k.time) < 0.001 }) {
                entries.append(Entry(time: k.time, image: k.image, etag: k.etag, thumb: Self.thumb(k.image)))
                entries.sort { $0.time < $1.time }
            }
            if let b = backfill {
                if k.time <= frontier + 0.001 {
                    frontier = max(frontier, b.top)
                    backfill = nil
                } else {
                    // 夹缝里又找到一张：接着探它前面
                    backfill = (b.top, min(b.below, k.time))
                }
            } else if forward, frontier.isFinite, k.time > frontier + 0.001 {
                // 往前探到一张新的：它和 frontier 之间先补一遍，补完才算确认到 target
                backfill = (target, k.time)
            } else {
                frontier = max(frontier, target)
            }
        }
    }

    /// 按播放器的时钟换上该用的那一张；同一个镜头里往下一张渐变（分 10 档，变了一档才交一次）
    private func present(at t: Double, show: (CGImage) -> Void) {
        let tt = t + Self.presentAhead
        guard let i = entries.lastIndex(where: { $0.time <= tt }) else { return }
        if i > 0 { entries.removeFirst(i) }
        let cur = entries[0]
        var step = 0
        var image = cur.image
        if entries.count > 1 {
            let next = entries[1]
            let gap = next.time - cur.time
            if gap > 0.2, gap < 10, Self.distance(cur.thumb, next.thumb) < Self.sameShot {
                step = min(10, max(0, Int(((tt - cur.time) / gap * 10).rounded(.down))))
                if step > 0, let mixed = Self.blend(cur.image, next.image, Double(step) / 10) { image = mixed }
                else { step = 0 }
            }
        }
        if let s = shown, abs(s.time - cur.time) < 0.001, s.step == step { return }
        shown = (cur.time, step)
        show(image)
    }

    /// 8 × 5 的平均色（RGB，0…1）
    private static func thumb(_ image: CGImage) -> [Float] {
        let w = 8, h = 5
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let ok: Bool = px.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return [] }
        var out: [Float] = []
        out.reserveCapacity(w * h * 3)
        for i in 0..<(w * h) {
            out.append(Float(px[i * 4]) / 255)
            out.append(Float(px[i * 4 + 1]) / 255)
            out.append(Float(px[i * 4 + 2]) / 255)
        }
        return out
    }

    /// 两张小图的平均色差（0…1）；算不了当作差很多（不渐变）
    private static func distance(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 1 }
        var sum: Float = 0
        for i in 0..<a.count { sum += abs(a[i] - b[i]) }
        return sum / Float(a.count)
    }

    /// a、b 按 w（0…1，b 的份量）混成一张（和 a 一样大）
    private static func blend(_ a: CGImage, _ b: CGImage, _ w: Double) -> CGImage? {
        let width = a.width, height = a.height
        guard width > 0, height > 0,
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let r = CGRect(x: 0, y: 0, width: width, height: height)
        ctx.interpolationQuality = .medium
        ctx.draw(a, in: r)
        ctx.setAlpha(CGFloat(w))
        ctx.draw(b, in: r)
        return ctx.makeImage()
    }
}
