import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking        // 只有 Linux 上测的时候要
#endif

/// 取一份外挂字幕的结果
enum SidecarGot: Sendable {
    case cues([RemuxCue])
    /// 图形的（.sup）：要哪一段认哪一段
    case pictures(SidecarPictures)
    /// 没有：空的、删掉了、不给看
    case none
    /// 服务器忙、断了一下：过一会儿再来。带着它说的秒数
    case later(Double?)
}

/// 放一部片时旁边那几条字幕取到哪儿了（在本机换封装的 ExternalReel、转发转码的 ExternalRelay 共用一套）。
/// 播放器每一段都来要一次：没有的记住，不再去问；忙的隔一会儿，整部片最多再要三次；一条同时只有一个请求
final class SidecarTexts: @unchecked Sendable {
    let list: [ExternalReel.Sidecar]
    /// 再要之前各隔多少秒（测试里调小）
    nonisolated(unsafe) static var pauses: [Double] = [5, 30, 120]

    private struct Slot {
        var job: Task<SidecarGot, Never>?
        var done: SidecarGot?
        var tries = 0
        var after = Date.distantPast
    }

    private let http: ExternalHTTP
    private let duration: Double
    private let lock = NSLock()
    private var slots: [Slot]
    private var closed = false

    /// duration：片长，认片尾的署名用（0 = 不知道）
    init(_ list: [ExternalReel.Sidecar], http: ExternalHTTP, duration: Double) {
        self.list = list
        self.http = http
        self.duration = duration
        slots = list.map { s in Slot(done: s.cues.map { .cues($0) }) }
    }

    private func sync<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    func close() {
        let jobs = sync { () -> [Task<SidecarGot, Never>] in closed = true; return slots.compactMap(\.job) }
        for j in jobs { j.cancel() }
    }

    /// 先去取着，不等
    func start(_ j: Int) { _ = begin(j) }

    /// 第 j 条，最多等这么久。这会儿还没有的是 nil（接着取，下一段来要时多半就有了）
    func got(_ j: Int, within seconds: Double) async -> SidecarGot? {
        switch begin(j) {
        case .done(let g): return g
        case .busy(let t): return settled(await ExternalOnline.value(of: t, within: seconds))
        case .resting: return nil
        }
    }

    private func settled(_ g: SidecarGot?) -> SidecarGot? {
        if case .later? = g { return nil }
        return g
    }

    private enum State { case done(SidecarGot), busy(Task<SidecarGot, Never>), resting }

    private func begin(_ j: Int) -> State {
        sync {
            guard list.indices.contains(j), !closed else { return .done(.none) }
            if let g = slots[j].done { return .done(g) }
            if let t = slots[j].job { return .busy(t) }
            guard Date() >= slots[j].after else { return .resting }
            let s = list[j]
            let t = Task { [http, duration] in
                let g = await SidecarFetch.get(s, http: http, duration: duration)
                self.finish(j, g)
                return g
            }
            slots[j].job = t
            return .busy(t)
        }
    }

    private func finish(_ j: Int, _ g: SidecarGot) {
        sync {
            slots[j].job = nil
            guard case .later(let asked) = g else { slots[j].done = g; return }
            guard slots[j].tries < Self.pauses.count else { slots[j].done = SidecarGot.none; return }
            slots[j].after = Date().addingTimeInterval(asked ?? Self.pauses[slots[j].tries])
            slots[j].tries += 1
        }
    }
}

/// 去取一份。开放之前认语言的、放的时候要的，同一个地址同时只有一个请求；刚取到过的先留着
enum SidecarFetch {
    private final class Shelf: @unchecked Sendable {
        let lock = NSLock()
        var jobs: [String: Task<SidecarGot, Never>] = [:]
        var kept: [(key: String, at: Date, cues: [RemuxCue])] = []
        func sync<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }
    }

    private static let shelf = Shelf()
    /// 重新打开（自动恢复、换音轨、放完又点开）时不用再取：留十分钟，最多四十份
    private static let life = 600.0, most = 40

    /// 只要一次，不重试
    static func get(_ s: ExternalReel.Sidecar, http: ExternalHTTP, duration: Double) async -> SidecarGot {
        if let c = s.cues { return .cues(c) }
        if let fetch = s.fetch {
            // Cuven 找来的：它自己试过几遍了
            guard let d = await fetch() else { return .none }
            let c = RemuxSubtitles.parse(d, ext: s.ext, duration: duration)
            return c.isEmpty ? .none : .cues(c)
        }
        guard let url = s.url else { return .none }
        let key = url.absoluteString
        let t = shelf.sync { () -> Task<SidecarGot, Never> in
            shelf.kept.removeAll { Date().timeIntervalSince($0.at) > life }
            if let k = shelf.kept.first(where: { $0.key == key }) { return Task { .cues(k.cues) } }
            if let t = shelf.jobs[key] { return t }
            let t = Task { () -> SidecarGot in
                let g = await load(s, url, http, duration)
                shelf.sync {
                    shelf.jobs[key] = nil
                    guard case .cues(let c) = g, !url.isFileURL else { return }
                    shelf.kept.append((key, Date(), c))
                    if shelf.kept.count > most { shelf.kept.removeFirst() }
                }
                return g
            }
            shelf.jobs[key] = t
            return t
        }
        return await t.value
    }

    private static func load(_ s: ExternalReel.Sidecar, _ url: URL, _ http: ExternalHTTP, _ duration: Double) async -> SidecarGot {
        var r = URLRequest(url: url)
        for (k, v) in s.headers { r.setValue(v, forHTTPHeaderField: k) }
        // 片子里带的那些，服务器第一次要把整部读一遍才抽得出来
        r.timeoutInterval = 75
        do {
            // 图形的整部有几十 MB
            let (d, res) = try await http.send(r, limit: s.isPicture ? 128 << 20 : 12 << 20)
            switch res.statusCode {
            case 200:
                if s.isPicture { return SidecarPictures(d, lang: s.lang, duration: duration).map { .pictures($0) } ?? .none }
                let c = RemuxSubtitles.parse(d, ext: s.ext, duration: duration)
                return c.isEmpty ? .none : .cues(c)
            case 408, 429, 500...: return .later(wait(res.value(forHTTPHeaderField: "Retry-After")))
            default: return .none
            }
        } catch {
            switch error as? ExternalError {
            case .unreachable?, .unplugged?, .fetching?, .cancelled?, nil: return .later(nil)
            default: return .none
            }
        }
    }

    /// Retry-After：秒数，或者一个时刻
    static func wait(_ s: String?, now: Date = Date()) -> Double? {
        guard let v = s?.trimmingCharacters(in: .whitespaces), !v.isEmpty else { return nil }
        if let n = Double(v) { return n.isFinite && n >= 0 ? min(n, 6 * 3600) : nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return f.date(from: v).map { min(max(0, $0.timeIntervalSince(now)), 6 * 3600) }
    }
}

extension ExternalReel.Sidecar {
    /// 图形的（蓝光的 PGS，.sup）：字是画好的，在本机认
    var isPicture: Bool { ext == "sup" }
}

/// 一份 .sup：一屏一屏的图。播放器要哪一段就认哪一段，认过的留着
final class SidecarPictures: @unchecked Sendable {
    /// 一屏在文件里的哪儿。stands：不用接着前面的解
    private struct Screen { var from: Double, range: Range<Int>, stands: Bool }

    private let data: Data
    private let screens: [Screen]
    private let sub: RemuxIndex.Subtitle
    private let duration: Double
    private let reader = EngineCaptions()
    private let lock = NSLock()
    private var read: [Int: Task<[RemuxCue]?, Never>] = [:]

    var count: Int { screens.count }

    /// 不是 .sup、一屏都没有的是 nil
    init?(_ d: Data, lang: String, duration: Double) {
        let list = Self.scan(d)
        guard !list.isEmpty else { return nil }
        data = d
        screens = list
        self.duration = duration > 0 ? duration : (list.last?.from ?? 0) + 60
        sub = RemuxIndex.Subtitle(lang: lang, name: "", isDefault: false, forced: false, hearingImpaired: false, number: 0, format: .picture, codec: "hdmv_pgs_subtitle")
    }

    /// 一节：「PG」、时间（90 kHz）、解码时间、类型、长度、内容。一屏从 0x16 那一节起
    private static func scan(_ d: Data) -> [Screen] {
        d.withUnsafeBytes { (b: UnsafeRawBufferPointer) -> [Screen] in
            var out: [Screen] = [], p = 0
            while p + 13 <= b.count, b[p] == 0x50, b[p + 1] == 0x47 {
                let end = p + 13 + Int(b[p + 11]) << 8 + Int(b[p + 12])
                guard end <= b.count else { break }
                if b[p + 10] == 0x16 {
                    let t = (2..<6).reduce(0) { $0 << 8 | Int(b[p + $1]) }
                    out.append(Screen(from: Double(t) / 90_000, range: p..<end, stands: p + 20 < end && b[p + 20] & 0xC0 != 0))
                } else if let last = out.last {
                    out[out.count - 1].range = last.range.lowerBound..<end
                }
                p = end
            }
            // 时间没有倒着走的
            return zip(out, out.dropFirst()).allSatisfy({ $0.from <= $1.from }) ? out : out.enumerated().sorted { ($0.element.from, $0.offset) < ($1.element.from, $1.offset) }.map(\.element)
        }
    }

    /// 去掉每一节前面的「PG」和两个时间：和 MKV 里的一块一样
    private func block(_ s: Screen) -> Data {
        var out = Data(capacity: s.range.count), p = data.startIndex + s.range.lowerBound
        let end = data.startIndex + s.range.upperBound
        while p + 13 <= end {
            let next = min(end, p + 13 + Int(data[p + 11]) << 8 + Int(data[p + 12]))
            out.append(data[(p + 10)..<next])
            p = next
        }
        return out
    }

    /// 从 from 到 to 这一段里有哪几句（跨着两段的两边都给，时间是整句的）
    func cues(from: Double, to: Double) async -> [RemuxCue] {
        let t = job(from, to)
        if let c = await t.value { return c }
        forget(from, t)
        return []
    }

    private func job(_ from: Double, _ to: Double) -> Task<[RemuxCue]?, Never> {
        lock.lock()
        defer { lock.unlock() }
        let key = Int((from * 1000).rounded())
        if let t = read[key] { return t }
        let t = Task.detached(priority: .userInitiated) { await self.make(from, to) }
        read[key] = t
        return t
    }

    /// 没认出来的（EngineCaptions.cues）不记：下次要再认
    private func forget(_ from: Double, _ t: Task<[RemuxCue]?, Never>) {
        lock.lock()
        defer { lock.unlock() }
        let key = Int((from * 1000).rounded())
        if read[key] == t { read[key] = nil }
    }

    private func make(_ from: Double, _ to: Double) async -> [RemuxCue]? {
        let end = screens.firstIndex { $0.from >= to } ?? screens.count
        guard end > 0 else { return [] }
        // 从这一段开始时还在屏幕上的那一屏起；只写了变动的，再往前找到能单独解的
        var first = max(0, (screens.firstIndex { $0.from > from } ?? screens.count) - 1), steps = 0
        while first > 0, steps < 64, !screens[first].stands { first -= 1; steps += 1 }
        guard first < end else { return [] }
        let blocks = (first..<end).map { i in
            (from: screens[i].from, length: i + 1 < screens.count ? screens[i + 1].from - screens[i].from : nil as Double?, data: block(screens[i]))
        }
        return await reader.cues(blocks, sub, window: (from, to), cut: false).map { SubtitleClean.clean($0, duration: duration, partial: true) }
    }
}
