import Foundation

/// 本机换封装：苹果的播放器打不开 MKV，把它现场换成 fMP4 的 HLS，再由本机的小服务器（PrecacheServer）喂给播放器。
/// 算法和 Worker（Stream_v25.js「MKV → HLS」）是同一套：视频一个字节不动，杜比视界 P7 改写成 8.1，
/// 时间轴整体后移 10 秒。改了一边，另一边也要跟着改（tests/remux.mjs 逐字节比对两边的输出）。
/// 这个目录里只用 Foundation：Linux 上能单独编出来测

/// 一份能随机读的文件
protocol RemuxSource: Sendable {
    var size: Int64 { get }
    /// 读 [lowerBound, upperBound)；超出文件尾的那一截不算错，照实少给
    func read(_ range: Range<Int64>) async throws -> Data
}

enum RemuxError: Error, Equatable, Sendable {
    /// 不是 Matroska
    case notMatroska
    /// 没有 Cues（关键帧索引），没法分段
    case noCues
    case noVideo
    case encrypted
    /// 苹果解不了的视频编码（「MPEG-2」「VC-1」…）
    case unsupportedVideo(String)
    case damaged(String)

    /// 是画面的编码系统解不了，别的都好好的
    var isPicture: Bool { if case .unsupportedVideo = self { return true } else { return false } }
}

/// 从 MKV 里取出来的一帧（压缩的，原样）：转码的音轨用
struct RemuxFrame: Sendable {
    /// 这一帧的时刻（纳秒，影片自己的时间，没有加那 10 秒）
    var ns: Int64
    var key: Bool
    var data: Data
}

/// 一段声音的转码单子：苹果解不了的音轨（DTS、TrueHD、Opus…）→ AC-3。
/// 字段和 audio-tx/worker.js 收的那份头一样（那边是云端的，这里是本机的），解码、对齐、编码的规矩也一样
struct RemuxAudioJob: Sendable {
    struct Unit: Sendable {
        /// 这一帧的起点：输出采样率下的采样序号，已经吸附到源帧网格
        var t: Int64
        var key: Bool
        /// 在 payload 里的位置
        var range: Range<Int>
    }
    /// 1 DTS、2 TrueHD、3 MLP、4 Opus、5 Vorbis、6–11 和 14 PCM、12 MP2、13 MP3（audio-tx/tx.c 的 pick_decoder）
    var kind: Int
    var rate: Int
    var channels: Int
    var bits: Int
    var extra: Data?
    var outChannels: Int
    var bitrate: Int
    /// 这一段从哪个采样开始（落在全局 AC-3 帧网格上）、要几帧（一帧 1536 个采样）
    var start: Int64
    var frames: Int
    var units: [Unit]
    var payload: Data
}
