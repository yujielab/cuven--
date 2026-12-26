import Foundation

/// 一段的拆装：把这一段的字节一截一截喂进来，出 fMP4 分片。一次只在一个任务里用。
/// 分段边界：Cues 里写了块在簇里的位置就按字节位置切；没写就从簇头开始，以「时间到了的那个关键帧」为界。
/// 相邻两段用同一个判定，每个块恰好落在一段里，不重不漏。
/// 双轨式杜比的增强层例外：它和基础层对应的那一帧可能在分界的另一边。段首之前同一簇里的照样看；
/// 到了段尾还有几帧没等到 RPU 的，接着往后找（linger），这时只看增强层的块
final class RemuxSegment {
    struct Wants: Sendable {
        /// 视频（连同复用进来的默认音轨）
        var video = true
        /// 单独出分段的直通音轨
        var audio: Set<Int> = []
        /// 要转码的音轨：留源帧
        var raw: Set<Int> = []
        /// 文字字幕：留块
        var subs: Set<Int> = []
    }

    /// 后面的字节用不着了
    private(set) var isDone = false
    /// 半路遇到坏的地方：前面拆出来的照给，后面的不要了
    private(set) var isDamaged = false

    private let videoTrack: Int
    /// 双轨式杜比的增强层
    private let layer: RemuxIndex.Video.Layer?
    private let plan: RemuxIndex.Plan
    private let scale: Double
    /// 到这儿为止（不含）
    private var limit: Int
    private var received: Int

    // MARK: 拆簇的进度

    /// 下一个元素在文件里的位置
    private var position: Int
    /// 还不够一个元素的那一截，和从元素开头起至少要攒够多少
    private var held: [UInt8] = []
    private var need = 0
    /// 正在跳过的元素还剩多少
    private var skip = 0
    private var clusterTime = 0
    private var skipping: Bool
    private var startBlock = -1
    private var endBlock = -1
    private var endPending = false
    private var delivered = false
    /// 这一段的块都收齐了，只差几帧的 RPU
    private var lingering = false

    // MARK: 往哪儿出

    /// 一个轨道号上的块给谁
    private struct Route {
        var muxed = false
        var voices: [Int] = []
        var raws: [Int] = []
        var texts: [Int] = []
    }

    private var routes: [Int: Route] = [:]
    private var sync = RemuxLayerSync()
    private let video: RemuxPicture?
    private var muxed: RemuxVoice?
    private var voices: [Int: RemuxVoice] = [:]
    private var raws: [Int: RemuxRaw] = [:]
    private var texts: [Int: [RemuxSubtitleBlock]] = [:]
    private var ready: [Data] = []
    private var started = false
    /// 上次封片以来收了多少
    private var bytes = 0
    private var sequence: Int
    private var finished = false

    static let fragmentBytes = 6 << 20
    /// 一个块再大也不会超过这些：多半是坏了
    private static let largestFrame = 64 << 20, largestOther = 16 << 20

    init(_ index: RemuxIndex, _ segment: Int, wants: Wants) {
        videoTrack = index.video.number
        layer = wants.video ? index.video.layer : nil
        let k = max(0, min(segment, index.segmentCount - 1))
        let empty = RemuxIndex.Plan(start: 0, startRelative: -2, startTime: 0, first: true, end: 0)
        plan = index.segmentCount > 0 ? index.plan(k) : empty
        scale = Double(index.scale)
        limit = max(plan.start, plan.end)
        received = plan.start
        position = plan.start
        skipping = !plan.first
        sequence = k * 10000 + 1
        if wants.video {
            // 先按这一段的平均码率要一块内存，少搬几回
            let seconds = index.durations.indices.contains(k) ? max(0.5, index.durations[k]) : 6
            video = RemuxPicture(index.video, expected: Int(Double(limit - plan.start) / seconds * 1.4))
            if let i = index.muxed, index.audio.indices.contains(i) {
                muxed = RemuxVoice(index.audio[i], sequence: sequence)
                routes[index.audio[i].number, default: Route()].muxed = true
            }
        } else {
            video = nil
        }
        for i in wants.audio.sorted() where index.audio.indices.contains(i) && index.audio[i].mode == .copy {
            voices[i] = RemuxVoice(index.audio[i], sequence: sequence)
            routes[index.audio[i].number, default: Route()].voices.append(i)
        }
        for i in wants.raw.sorted() where index.audio.indices.contains(i) {
            guard let r = RemuxRaw(index.audio[i]) else { continue }
            raws[i] = r
            routes[index.audio[i].number, default: Route()].raws.append(i)
        }
        for i in wants.subs.sorted() where index.subs.indices.contains(i) {
            texts[i] = []
            routes[index.subs[i].number, default: Route()].texts.append(i)
        }
    }

    /// 喂一截（多大都行，接着上一截）；回已经拼好的视频分片，一片大约一秒
    func feed(_ data: Data) throws -> [Data] {
        guard !isDone, !finished else { return [] }
        try guarded { try data.withUnsafeBytes { try take($0) } }
        return drain()
    }

    /// 没有更多字节了：剩下的都出来
    func finish() throws -> [Data] {
        guard !finished else { return [] }
        if !isDone {
            // 文件比索引里说的短：手上这点当作最后一截
            limit = received
            try guarded { if !held.isEmpty { _ = try held.withUnsafeBytes { try parse($0) } } }
        }
        isDone = true
        finished = true
        held = []
        try synced(sync.rest())
        try flush(final: true)
        for v in voices.values { v.publish(final: true) }
        return drain()
    }

    /// 一条直通音轨自己的媒体分段（finish 以后）
    func audioSegment(_ i: Int) -> Data { voices[i]?.segment ?? Data() }

    /// 一条要转码的音轨到目前为止的源帧
    func rawFrames(_ i: Int) -> [RemuxFrame] { raws[i]?.frames ?? [] }

    func subtitleBlocks(_ i: Int) -> [RemuxSubtitleBlock] { texts[i] ?? [] }

    private func drain() -> [Data] {
        defer { ready = [] }
        return ready
    }

    /// 已经拆出东西来了的就到此为止：宁可少半段，也别让播放器整部片停在这儿
    private func guarded(_ body: () throws -> Void) throws {
        do { try body() } catch {
            isDone = true
            isDamaged = true
            if !delivered { finished = true; throw error }
        }
    }

    // MARK: 拆

    private func take(_ all: UnsafeRawBufferPointer) throws {
        let chunk = UnsafeRawBufferPointer(rebasing: all[0..<min(all.count, max(0, limit - received))])
        received += chunk.count
        var at = 0
        while at < chunk.count, !isDone {
            if skip > 0 {
                let n = min(skip, chunk.count - at)
                skip -= n
                position += n
                at += n
            } else if held.isEmpty {
                at += try parse(UnsafeRawBufferPointer(rebasing: chunk[at...]))
                if !isDone, skip == 0, at < chunk.count {
                    held.reserveCapacity(need)
                    held.append(contentsOf: chunk[at...])
                    at = chunk.count
                }
            } else {
                let n = min(max(1, need - held.count), chunk.count - at)
                held.append(contentsOf: chunk[at..<at + n])
                at += n
                guard held.count >= need else { continue }
                let used = try held.withUnsafeBytes { try parse($0) }
                let left = held.count - used
                if left <= n {
                    // 多攒的就是刚才那几个字节：退回去，后面直接在这一截上接着拆
                    at -= left
                    held.removeAll(keepingCapacity: true)
                } else if used > 0 {
                    held.removeFirst(used)
                }
            }
        }
        if received >= limit { isDone = true }
    }

    private enum Step {
        /// 从元素开头起要这么多字节才看得明白
        case more(Int)
        /// 这个元素看完了，一共多长（可能还没收齐，剩下的跳过）
        case next(Int)
        case end
    }

    /// 从一个元素的开头往下拆，拆到不够为止；回吃掉了几个字节
    private func parse(_ w: UnsafeRawBufferPointer) throws -> Int {
        var p = 0
        while true {
            switch try element(UnsafeRawBufferPointer(rebasing: w[p...])) {
            case .end:
                isDone = true
                return p
            case .more(let n):
                need = n
                return p
            case .next(let n):
                let now = min(n, w.count - p)
                position += now
                p += now
                skip = n - now
                if p == w.count { need = 0; return p }
            }
        }
    }

    private func peek(_ w: UnsafeRawBufferPointer, _ from: Int, _ to: Int) -> RemuxBytes {
        let a = max(0, min(from, w.count))
        return RemuxBytes([UInt8](w[a..<max(a, min(to, w.count))]))
    }

    private func element(_ w: UnsafeRawBufferPointer) throws -> Step {
        let rest = limit - position
        if endBlock >= 0, position >= endBlock, !lingering, !linger() { return .end }
        if rest < 2 { return .end }
        let first = min(16, rest)
        if w.count < first { return .more(first) }
        let h = peek(w, 0, first)
        guard let id = try Ebml.id(h, 0, h.count), let sz = try Ebml.size(h, id.length, h.count) else { return .end }
        let head = id.length + sz.length, total = head + sz.value
        if id.value == MkvID.cluster {
            let data = position + head
            if position == plan.start, plan.startRelative >= 0 { startBlock = data + plan.startRelative }
            if position == plan.endCluster, !lingering {
                if plan.endRelative >= 0 { endBlock = data + plan.endRelative } else { endPending = true }
            }
            return .next(head)
        }
        if MkvID.endsClusters(id.value) { return .end }
        guard sz.value >= 0 else { throw RemuxError.damaged("unknown size") }
        if id.value == MkvID.timestamp {
            guard sz.value <= 16 else { throw RemuxError.damaged("timestamp") }
            if total > rest { return .end }
            if w.count < total { return .more(total) }
            clusterTime = Ebml.uint(peek(w, head, total), 0, sz.value)
            return .next(total)
        }
        guard id.value == MkvID.simpleBlock || id.value == MkvID.blockGroup else { return .next(total) }
        if skipping, startBlock >= 0 {
            if position >= startBlock { skipping = false } else if layer == nil { return .next(total) }
        }
        return try block(w, h, simple: id.value == MkvID.simpleBlock, head: head, total: total, rest: rest)
    }

    /// 先看块头里的轨道号，决定要不要把整块留下来
    private func block(_ w: UnsafeRawBufferPointer, _ h: RemuxBytes, simple: Bool, head: Int, total: Int, rest: Int) throws -> Step {
        var bh = simple && head + 4 <= min(h.count, total) ? MkvBlockHead(h, head, min(h.count, total)) : nil
        if simple, bh == nil {
            let n = min(total, head + 48, rest)
            if w.count < n { return .more(n) }
            bh = MkvBlockHead(peek(w, 0, n), head, n)
        }
        // 组里「块」多半排第一；前面夹了附加数据的，跳过去再认
        var p = head
        while !simple, p < total, p < Self.largestOther {
            let n = min(total, p + 48, rest)
            if w.count < n { return .more(n) }
            let u = peek(w, p, n)
            guard let id = try Ebml.id(u, 0, u.count), let sz = try Ebml.size(u, id.length, u.count), sz.value >= 0 else { break }
            let data = id.length + sz.length
            if id.value == MkvID.block { bh = MkvBlockHead(u, data, u.count); break }
            p += data + sz.value
        }
        guard let bh else { return .next(total) }
        let isVideo = bh.track == videoTrack, isLayer = layer?.number == bh.track
        let watch = isVideo && ((skipping && startBlock < 0) || endPending)
        let route = routes[bh.track], wanted = !lingering && (isVideo ? video != nil : route != nil)
        let time = clusterTime + bh.relative
        if !isLayer, !(wanted && (!skipping || watch)), simple || !watch {
            if watch, bh.flags & 0x80 != 0, boundary(time), !linger() { return .end }
            return .next(total)
        }

        if total > rest { return .end }
        guard total <= (isVideo ? Self.largestFrame : Self.largestOther) else { throw RemuxError.damaged("block size") }
        if w.count < total { return .more(total) }
        var body: Range<Int>?, duration = -1, key = bh.flags & 0x80 != 0
        if simple { body = head..<total } else {
            var p = head, reference = false
            while p < total {
                let u = peek(w, p, min(p + 24, total))
                guard let id = try Ebml.id(u, 0, u.count), let sz = try Ebml.size(u, id.length, u.count), sz.value >= 0 else { break }
                let data = p + id.length + sz.length
                switch id.value {
                case MkvID.block: body = data..<max(data, min(total, data + sz.value))
                case MkvID.blockDuration: duration = Ebml.uint(u, id.length + sz.length, min(sz.value, 8))
                case MkvID.referenceBlock: reference = true
                default: break
                }
                p = data + sz.value
            }
            key = !reference
        }
        if watch, key, boundary(time) { return linger() ? .next(total) : .end }
        guard let body, isLayer || (!skipping && wanted) else { return .next(total) }
        let start = peek(w, body.lowerBound, min(body.lowerBound + 11, body.upperBound))
        guard let again = MkvBlockHead(start, 0, start.count) else { return .next(total) }
        let data = body.lowerBound + again.data..<body.upperBound
        var frames = [data]
        if bh.flags & 6 != 0 {
            // 拆不开的那一块不要，别的照放
            let u = peek(w, data.lowerBound, data.upperBound)
            guard let laces = try? MkvBlockHead.laces(u, 0, u.count, bh.flags) else { return .next(total) }
            frames = laces.map { data.lowerBound + $0.lowerBound..<data.lowerBound + $0.upperBound }
        }
        if isLayer {
            if let layer, let f = frames.first, let rpu = RemuxLayerSync.rpu(UnsafeRawBufferPointer(rebasing: w[f]), layer) {
                try synced(sync.layer(time, rpu))
                if due { try flush(final: false) }
            }
            return lingering && sync.isEmpty ? .end : .next(total)
        }
        try deliver(w, isVideo ? nil : route, time, key, duration, frames)
        return .next(total)
    }

    /// 段尾到了。双轨式杜比还有几帧在等 RPU 的，接着往后找；false = 不用找了
    private func linger() -> Bool {
        guard !sync.isEmpty else { return false }
        (lingering, skipping, endPending) = (true, false, false)
        return true
    }

    /// 一个视频关键帧到了：是不是该开始、该结束了。true = 这一段到此为止
    private func boundary(_ time: Int) -> Bool {
        if endPending, time >= plan.endTime { return true }
        if skipping, time >= plan.startTime { skipping = false }
        return false
    }

    // MARK: 装

    private var due: Bool { (video?.readySeconds ?? 0) >= 1 || bytes >= Self.fragmentBytes }

    /// 等到了 RPU 的几帧
    private func synced(_ frames: [RemuxLayerSync.Frame]) throws {
        for f in frames { bytes += try f.data.withUnsafeBytes { try video?.add($0, ns: Double(f.time) * scale, key: f.key, rpu: f.rpu) ?? 0 } }
    }

    /// route 是 nil：视频
    private func deliver(_ w: UnsafeRawBufferPointer, _ route: Route?, _ time: Int, _ key: Bool, _ duration: Int, _ frames: [Range<Int>]) throws {
        let ns = Double(time) * scale
        delivered = true
        guard let route else {
            guard let video, let f = frames.first else { return }
            if layer != nil {
                // 第一个关键帧之前的本来就不要，不用等
                guard started || key else { return }
                started = true
                try synced(sync.base(.init(time: time, key: key, data: [UInt8](w[f]))))
            } else {
                bytes += try video.add(UnsafeRawBufferPointer(rebasing: w[f]), ns: ns, key: key)
            }
            if due { try flush(final: false) }
            return
        }
        if route.muxed, let muxed {
            bytes += muxed.add(w, frames, ns)
            if bytes >= Self.fragmentBytes { try flush(final: false) }
        }
        for i in route.voices {
            _ = voices[i]?.add(w, frames, ns)
            voices[i]?.publish(final: false)
        }
        for i in route.raws { raws[i]?.add(w, frames, ns, key) }
        if let f = frames.first {
            for i in route.texts { texts[i]?.append(RemuxSubtitleBlock(time: time, duration: duration, data: Data(w[f]))) }
        }
    }

    /// 视频一串 + 音频第一串装在一个 moof 里；音频断过档的，后面几串各装各的（一个 moof 里每条轨只放一串）
    private func flush(final: Bool) throws {
        bytes = 0
        guard let video else { return }
        let picture = video.run(final: final), sounds = muxed?.drain() ?? []
        var runs: [RemuxRun] = []
        if let picture { runs.append(picture) }
        if let muxed, let s = sounds.first { runs.append(s.run(id: 2, muxed.audio)) }
        guard !runs.isEmpty else { return }
        ready.append(try video.take(picture?.size ?? 0, header: RemuxRun.header(sequence, runs), tail: sounds.first?.payload ?? []))
        sequence += 1
        for s in sounds.dropFirst() {
            guard let muxed else { break }
            ready.append(Data(RemuxRun.header(sequence, [s.run(id: 2, muxed.audio)]) + s.payload))
            sequence += 1
        }
    }
}
