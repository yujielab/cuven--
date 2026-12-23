// 改坏的文件不许崩、不许卡、不许吃光内存；还有量一段要多少 CPU 和内存
import Foundation

/// 正在做哪一个：出错时一起打出来
nonisolated(unsafe) var working = ""

private func now() -> Double { ProcessInfo.processInfo.systemUptime }

/// 把一份好文件改坏：砍尾巴、翻几个字节、换掉一截、整段垃圾、头上的长度乱写
private func broken(_ good: Data, _ dice: inout Dice) -> Data {
    var d = good
    switch dice.pick(8) {
    case 0: return d.prefix(dice.pick(d.count))
    case 1:
        for _ in 0..<1 + dice.pick(8) { d[dice.pick(d.count)] = UInt8(dice.pick(256)) }
    case 2:
        // 头部最要紧：多翻几个
        for _ in 0..<1 + dice.pick(20) { d[dice.pick(min(d.count, 6000))] = UInt8(dice.pick(256)) }
    case 3:
        let a = dice.pick(d.count), n = min(d.count - a, 1 + dice.pick(4000))
        for i in a..<a + n { d[i] = UInt8(dice.pick(256)) }
    case 4:
        let a = dice.pick(d.count), n = min(d.count - a, dice.pick(50_000))
        d.removeSubrange(a..<a + n)
    case 5:
        // 长度、计数写成最大
        for _ in 0..<1 + dice.pick(4) { let a = dice.pick(min(d.count - 8, dice.pick(2) == 0 ? 6000 : d.count)); for i in 0..<1 + dice.pick(8) { d[a + i] = 0xFF } }
    case 6:
        // 某一种元素的头改掉
        let ids: [UInt8] = [0xA3, 0xA0, 0xA1, 0xE7, 0xBB, 0xB7, 0xAE, 0x1F, 0xEC]
        let from = ids[dice.pick(ids.count)], to = ids[dice.pick(ids.count)]
        var left = 1 + dice.pick(30), i = dice.pick(d.count)
        while i < d.count, left > 0 { if d[i] == from { d[i] = to; left -= 1 }; i += 1 }
    default:
        let head = dice.pick(2) == 0 ? 0 : 40 + dice.pick(400), n = min(d.count, head + 1 + dice.pick(20_000))
        d = d.prefix(n)
        for i in head..<n { d[i] = UInt8(dice.pick(256)) }
    }
    return d
}

func fuzz(_ path: String, _ count: Int, _ seed: Int) async throws {
    let good = try Data(contentsOf: URL(fileURLWithPath: path))
    var dice = Dice(seed), opened = 0, refused = 0, stopped = 0, clean = 0, slowest = 0.0
    // 好文件的索引配坏的内容：文件在播放中途被换掉就是这样
    let index = try await RemuxIndex.build(from: MemorySource(data: good))
    for n in 0..<count {
        let start = now(), bad = Data(broken(good, &dice)), source = MemorySource(data: bad)
        var use = index
        if n % 3 != 0 {
            do { use = try await RemuxIndex.build(from: source); opened += 1 } catch { refused += 1; continue }
        }
        _ = RemuxInit.video(use)
        _ = json(use)
        _ = RemuxPlaylist.master(use, transcoding: true, audioName: { $0.name }, subtitles: [])
        _ = RemuxPlaylist.video(use, transcoding: true)
        var wants = RemuxSegment.Wants()
        wants.audio = Set(use.audio.indices)
        wants.raw = Set(use.audio.indices)
        wants.subs = Set(use.subs.indices)
        for i in use.audio.indices { _ = RemuxInit.audio(use, i) }
        for k in Set([0, 1, dice.pick(max(1, use.segmentCount)), use.segmentCount - 1]).sorted() where k >= 0 && k < use.segmentCount {
            let r = use.range(of: k), d = try await source.read(r)
            let p = RemuxSegment(use, k, wants: wants)
            do {
                var at = d.startIndex
                while at < d.endIndex, !p.isDone {
                    let e = min(d.endIndex, at + 1 + dice.pick(100_000))
                    _ = try p.feed(d[at..<e])
                    at = e
                }
                _ = try p.finish()
                if p.isDamaged { stopped += 1 } else { clean += 1 }
            } catch { stopped += 1 }
            for i in use.audio.indices {
                _ = p.audioSegment(i)
                let j = RemuxTranscode.job(use, i, k, frames: p.rawFrames(i))
                _ = RemuxTranscode.fragments(use, i, k, ac3: j.units.prefix(8).map { _ in Data(count: 100) })
            }
            for i in use.subs.indices {
                _ = RemuxSubtitles.segment(use, sub: i, k, blocks: p.subtitleBlocks(i))
                _ = try? await RemuxSubtitles.segment(use, sub: i, k, from: source)
            }
        }
        slowest = max(slowest, now() - start)
    }
    print("{\"opened\":\(opened),\"refused\":\(refused),\"stopped\":\(stopped),\"clean\":\(clean),\"slowest\":\(Int(slowest * 1000))}")
}

private func cpu() -> Double {
    var u = rusage()
    getrusage(0, &u)                                // RUSAGE_SELF；这个名字在 Linux 和苹果上类型不一样
    return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6
}

/// 进程用过的最多内存（字节）。清零靠写 /proc/self/clear_refs，只有 Linux 上有
private func peak(reset: Bool = false) -> Int {
    if reset { try? "5".write(toFile: "/proc/self/clear_refs", atomically: false, encoding: .utf8) }
    let s = (try? String(contentsOfFile: "/proc/self/status", encoding: .utf8)) ?? ""
    let line = s.split(separator: "\n").first { $0.hasPrefix("VmHWM") } ?? ""
    return (Int(line.filter(\.isNumber)) ?? 0) << 10
}

func perf(_ path: String) async throws {
    let source = FileSource(path), index = try await RemuxIndex.build(from: source)
    // 最大的那一段
    guard let k = (0..<index.segmentCount).max(by: { index.range(of: $0).count < index.range(of: $1).count }) else { return }
    let bytes = try await source.read(index.range(of: k))
    var best = Double.infinity, largest = 0, out = 0, grown = 0
    for _ in 0..<5 {
        let before = peak(reset: true), start = cpu(), p = RemuxSegment(index, k, wants: .init())
        out = 0
        var at = 0
        // 给出去的分片马上放掉：播放器那头就是这样收的
        func took(_ parts: [Data]) { for d in parts { out += d.count; largest = max(largest, d.count) } }
        while at < bytes.count, !p.isDone {
            try autoreleasepoolIfAny {
                let e = min(bytes.count, at + 65536)
                took(try p.feed(bytes[at..<e]))
                at = e
            }
        }
        took(try p.finish())
        best = min(best, cpu() - start)
        grown = max(grown, peak() - before)
    }
    print("{\"segment\":\(bytes.count),\"out\":\(out),\"cpu\":\(best),\"fragment\":\(largest),\"memory\":\(grown)}")
}

private func autoreleasepoolIfAny(_ f: () throws -> Void) rethrows {
    #if canImport(ObjectiveC)
    try autoreleasepool(invoking: f)
    #else
    try f()
    #endif
}
