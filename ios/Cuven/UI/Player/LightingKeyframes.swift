import AVFoundation
import CoreGraphics
import Foundation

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

    /// 当前时刻之前最近的关键帧，按 SDR 解成小图；取不到（网络、缓存里没有、解不了）回 nil
    func frame(_ source: Source, at seconds: Double) async -> CGImage? {
        guard seconds.isFinite, seconds >= 0 else { return nil }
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
            return try? await gen.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
        case .hls(let master):
            guard let url = Self.stillURL(master: master, seconds: seconds) else { return nil }
            let gen = Self.generator(AVURLAsset(url: url))
            gen.requestedTimeToleranceBefore = .positiveInfinity
            gen.requestedTimeToleranceAfter = .positiveInfinity
            return try? await gen.image(at: .zero).image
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
