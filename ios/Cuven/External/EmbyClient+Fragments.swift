import Foundation

/// 服务器转码出来的 fMP4，转给播放器时过一道（ExternalRelay 每条流用一个；TS 和别的列表原样过）。
/// 播放器每跳一次，服务器就重起一次 ffmpeg，新的分段里时间又从 0 算起，声音和画面还各从各的 0：按影片时间给的外挂字幕全对不上，
/// 声音也要差零点几秒。Emby 一直这样，Jellyfin 到 10.10 为止也是。真正的起点只写在那一刻的 init.mp4 里（编辑列表），照它改回影片里的时间
final class EmbyFragments: @unchecked Sendable {
    /// 带上登录信息，把一个小文件整个取回来
    typealias Fetch = @Sendable (URL) async throws -> Data

    private struct Part { var start: Double; var map: Int }
    /// asking：正在要它的有几个
    private struct Map { var key: Int; var url: URL; var data: Data?; var asking = 0 }
    /// 一次 ffmpeg：base 是它的 0 秒大约在影片的哪儿，shift 是每条轨要加多少（按那条轨自己的刻度）
    private struct Job { var map: Int; var base: Double; var shift: [UInt32: Int64] }

    /// 拿到的 init.mp4 还是前一次的，隔几秒再看（测试里调小）
    var patience = 0.2

    private let lock = NSLock()
    private var maps: [Map] = []
    private var parts: [Int: Part] = [:]
    private var jobs: [Job] = []

    private func sync<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    // MARK: 转发的那一头用的

    /// 分段列表（主列表不用）经过时，在改地址之前：记下每一段从哪一秒起；Emby 给不了的最后一段去掉
    func list(_ text: String, at base: URL) -> String {
        let out = EmbyClient.trimmed(text)
        var map: Int?, at = 0.0, length = 0.0, found: [Int: Part] = [:]
        for line in out.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("#EXT-X-MAP:") {
                map = line.components(separatedBy: "URI=\"").dropFirst().first.flatMap { $0.components(separatedBy: "\"").first }
                    .flatMap { URL(string: $0, relativeTo: base)?.absoluteURL }.map(remember)
            } else if line.hasPrefix("#EXTINF:") {
                length = Double(line.dropFirst(8).prefix { $0 != "," }).flatMap { $0 >= 0 && $0 < 3600 ? $0 : nil } ?? 0
            } else if !line.hasPrefix("#"), found.count < 50_000 {
                if let map, let u = URL(string: String(line), relativeTo: base)?.absoluteURL { found[Self.key(u)] = Part(start: at, map: map) }
                at += length
            }
        }
        sync { parts.merge(found) { $1 } }
        return out
    }

    /// 播放器又来要 init.mp4：给它头一回拿到的那一份。后来的写着别的起点
    func header(_ url: URL) -> Data? {
        let k = Self.key(url)
        return sync { maps.first { $0.key == k }?.data.flatMap { $0.isEmpty ? nil : $0 } }
    }

    /// 要整份过手的：init.mp4 和它的分段。播放器只要一截（Range）也照整份去要，不然改不了
    func whole(_ url: URL) -> Bool {
        let k = Self.key(url)
        return sync { parts[k] != nil || maps.contains { $0.key == k } }
    }

    /// 去要一段之前先等 init.mp4 到手。续播时播放器两个一起要：后到的那个让服务器另起一次 ffmpeg，前一个就没人写了（Emby 4.7 回 500）。
    /// 没有人在要 init.mp4 的，只等 3 秒。每次 turn 都要配一个 done
    func turn(_ url: URL) async {
        let k = Self.key(url)
        let map: Int? = sync {
            if let i = maps.firstIndex(where: { $0.key == k }) { maps[i].asking += 1 }
            return parts[k]?.map
        }
        guard let map else { return }
        for n in 0..<1200 where sync({ maps[map].data == nil && (n < 60 || maps[map].asking > 0) }) {
            guard (try? await Task.sleep(nanoseconds: 50_000_000)) != nil else { return }
        }
    }

    /// 这个地址的事办完了，成没成都算
    func done(_ url: URL) {
        let k = Self.key(url)
        sync { if let i = maps.firstIndex(where: { $0.key == k }) { maps[i].asking -= 1 } }
    }

    /// 给这个地址的回应（200 的）配一个；不用管的是 nil
    func filter(_ url: URL, fetch: @escaping Fetch) -> Filter? {
        let k = Self.key(url)
        return sync {
            if let i = maps.firstIndex(where: { $0.key == k }) { return Filter(self, map: i, start: nil, fetch) }
            return parts[k].map { Filter(self, map: $0.map, start: $0.start, fetch) }
        }
    }

    /// 一个回应用一个：收到一截喂一截，回来的照发（可能暂时是空的），收完了再发 finish() 给的。总长不变
    final class Filter {
        private let owner: EmbyFragments, map: Int, start: Double?, fetch: Fetch
        /// 还没看完的：init.mp4 是整份，分段是到第一个 moof 为止、以后每个盒子的头
        private var held: [UInt8] = []
        private var shift: [UInt32: Int64]?
        private var skip = 0, open = false

        fileprivate init(_ owner: EmbyFragments, map: Int, start: Double?, _ fetch: @escaping Fetch) {
            (self.owner, self.map, self.start, self.fetch) = (owner, map, start, fetch)
        }

        func feed(_ d: Data) async -> Data {
            guard !open else { return d }
            held += d
            var out = Data(), at = 0
            guard let start else { return held.count > 1 << 20 ? give(up: &out, 0) : out }
            while true {
                if skip > 0 {
                    let n = min(skip, held.count - at)
                    out.append(contentsOf: held[at..<(at + n)])
                    at += n
                    skip -= n
                }
                guard skip == 0, let box = EmbyFragments.box(held, at) else { break }
                // 要改的盒子收全了才能动。头一个 moof 之前的都先压着：sidx 在它前面，可要加多少得看它
                let whole = held.count - at >= box.size
                if box.size < 8 || box.size > 16 << 20 && box.type != "mdat" || shift == nil && (box.type == "mdat" || held.count > 16 << 20) { return give(up: &out, at) }
                if shift == nil {
                    var end = at, moof: Range<Int>?
                    while moof == nil, let b = EmbyFragments.box(held, end), b.size >= 8, b.type != "mdat", held.count - end >= b.size {
                        if b.type == "moof" { moof = end..<(end + b.size) }
                        end += b.size
                    }
                    guard let moof else {
                        if let b = EmbyFragments.box(held, end), b.type == "mdat" || b.size < 8 || b.size > 16 << 20 { return give(up: &out, at) }
                        break
                    }
                    let s = await owner.shift(map, start, EmbyFragments.times(held, moof), fetch)
                    if s.isEmpty { return give(up: &out, at) }
                    shift = s
                }
                guard ["moof", "sidx"].contains(box.type) else { skip = box.size; continue }
                guard whole else { break }
                EmbyFragments.move(&held, at..<(at + box.size), shift ?? [:])
                skip = box.size
            }
            held.removeFirst(at)
            return out
        }

        /// 看不懂，或者用不着改：手里的连同后面的都原样过去
        private func give(up out: inout Data, _ at: Int) -> Data {
            out.append(contentsOf: held[at...])
            (open, held) = (true, [])
            return out
        }

        func finish() -> Data {
            if start == nil {
                if !open { EmbyFragments.plain(&held) }
                // 看不懂的也记一笔（空的）：后面的段不用再等它
                owner.keep(map, open || EmbyFragments.tracks(held).isEmpty ? Data() : Data(held))
            }
            defer { held = [] }
            return Data(held)
        }
    }

    // MARK: 要加多少

    private func remember(_ u: URL) -> Int {
        let k = Self.key(u)
        return sync {
            if let i = maps.firstIndex(where: { $0.key == k }) { return i }
            maps.append(Map(key: k, url: u, data: nil))
            return maps.count - 1
        }
    }

    private func keep(_ i: Int, _ d: Data) { sync { if maps[i].data?.isEmpty ?? true { maps[i].data = d } } }

    /// 地址里的令牌转发时去掉了，比的时候也不看它
    private static func key(_ u: URL) -> Int {
        let c = URLComponents(url: u, resolvingAgainstBaseURL: true)
        var h = Hasher()
        h.combine(c?.percentEncodedPath ?? u.path)
        for p in c?.percentEncodedQuery?.split(separator: "&") ?? [] where !["apikey", "api_key"].contains(p.prefix { $0 != "=" }.lowercased()) { h.combine(p) }
        return h.finalize()
    }

    /// 切的地方和列表里写的可以差一个关键帧的间隔，再多就是时间不对
    private static let slack = 40.0

    /// 空的 = 不用改
    fileprivate func shift(_ map: Int, _ start: Double, _ times: [(track: UInt32, time: Int64)], _ fetch: Fetch) async -> [UInt32: Int64] {
        // 片头那一段总是从 0 起的
        guard start > 1 else { return [:] }
        var first = sync { maps[map].data }
        for _ in 0..<80 where first == nil {
            guard (try? await Task.sleep(nanoseconds: 100_000_000)) != nil else { return [:] }
            first = sync { maps[map].data }
        }
        // 等不到的只等一次
        if first == nil { keep(map, Data()) }
        let was = first.map { Self.tracks([UInt8]($0)) } ?? [:]
        guard let ref = times.first(where: { was[$0.track] != nil }), let own = was[ref.track] else { return [:] }
        let time = Double(ref.time) / Double(own.scale), base = start - time
        guard abs(base) > 1, abs(base) < 1e7 else { return [:] }
        // 同一次 ffmpeg 里的，差多少是固定的
        if let j = sync({ jobs.last { $0.map == map && abs($0.base - base) < 1.5 } }) { return j.shift }
        let url = sync { maps[map].url }
        var out: [UInt32: Int64] = [:], by = 0.0
        for round in 0..<3 {
            // 写着别的起点的：刚重起的那一下，拿到的可能还是前一次的，过一会儿再看
            if round > 0 { try? await Task.sleep(nanoseconds: UInt64(patience * 1e9)) }
            let now = Self.tracks([UInt8]((try? await fetch(url)) ?? Data()))
            out = [:]
            for (id, a) in was {
                guard let b = now[id], b.scale == a.scale, b.empty > 0 else { continue }
                out[id] = b.empty - b.media + a.media
            }
            by = Double(out[ref.track] ?? 0) / Double(own.scale)
            if out[ref.track] == nil || abs(time + by - start) <= Self.slack { break }
        }
        // 播放器已经跳走了：这时的 init.mp4 多半是下一次的，看来的不能记下
        guard !Task.isCancelled else { return [:] }
        if abs(time + by - start) > Self.slack {
            // 没要来、里面没写，或者已经是别的一次的了：按列表里的来
            out = was.mapValues { Int64(base * Double($0.scale)) }
        } else if out[ref.track] == nil {
            // 它自己就是从早一点的关键帧切起的，时间没错
            out = [:]
        } else {
            // 没写起点的轨跟着这一条走
            for (id, a) in was where out[id] == nil { out[id] = Int64(by * Double(a.scale)) }
        }
        let job = Job(map: map, base: base, shift: out)
        sync {
            jobs.append(job)
            if jobs.count > 500 { jobs.removeFirst() }
        }
        return out
    }

    // MARK: MP4 的盒子

    fileprivate struct Track {
        /// 一秒多少刻度
        var scale: UInt32
        /// 编辑列表：开头空着多少、从媒体的哪儿起，都按这条轨的刻度
        var empty: Int64 = 0, media: Int64 = 0
    }

    private static func u32(_ b: [UInt8], _ i: Int) -> UInt32? {
        i >= 0 && i <= b.count - 4 ? UInt32(b[i]) << 24 | UInt32(b[i + 1]) << 16 | UInt32(b[i + 2]) << 8 | UInt32(b[i + 3]) : nil
    }

    private static func i64(_ b: [UInt8], _ i: Int) -> Int64? {
        guard let h = u32(b, i), let l = u32(b, i + 4) else { return nil }
        return Int64(bitPattern: UInt64(h) << 32 | UInt64(l))
    }

    /// 这个盒子是不是第 1 版的（时间写成 64 位）
    private static func long(_ b: [UInt8], _ r: Range<Int>) -> Bool { !r.isEmpty && r.upperBound <= b.count && b[r.lowerBound] == 1 }

    /// 从 i 起的那个盒子；头还没收全是 nil，大小写着「到末尾」的、写得不对的是 0
    fileprivate static func box(_ b: [UInt8], _ i: Int) -> (type: String, size: Int, head: Int)? {
        guard let n = u32(b, i), i + 8 <= b.count else { return nil }
        let type = String(decoding: b[(i + 4)..<(i + 8)], as: UTF8.self)
        guard n == 1 else { return (type, Int(n), 8) }
        guard let long = i64(b, i + 8) else { return nil }
        return (type, long >= 16 && long < 1 << 40 ? Int(long) : 0, 16)
    }

    /// 一个盒子里面的那些（范围不带头）
    private static func inside(_ b: [UInt8], _ r: Range<Int>) -> [(type: String, body: Range<Int>)] {
        var out: [(String, Range<Int>)] = [], at = r.lowerBound
        while out.count < 1000, let x = box(b, at), x.size >= x.head, x.size <= r.upperBound - at {
            out.append((x.type, (at + x.head)..<(at + x.size)))
            at += x.size
        }
        return out
    }

    private static func child(_ b: [UInt8], _ r: Range<Int>, _ path: String...) -> Range<Int>? {
        path.reduce(r) { r, t in r.flatMap { r in inside(b, r).first { $0.type == t }?.body } }
    }

    fileprivate static func tracks(_ b: [UInt8]) -> [UInt32: Track] {
        guard let moov = child(b, 0..<b.count, "moov"), let mvhd = child(b, moov, "mvhd"),
              let movie = u32(b, mvhd.lowerBound + (long(b, mvhd) ? 20 : 12)), movie > 0 else { return [:] }
        var out: [UInt32: Track] = [:]
        for t in inside(b, moov) where t.type == "trak" {
            guard let tkhd = child(b, t.body, "tkhd"), let id = u32(b, tkhd.lowerBound + (long(b, tkhd) ? 20 : 12)),
                  let mdhd = child(b, t.body, "mdia", "mdhd"), let scale = u32(b, mdhd.lowerBound + (long(b, mdhd) ? 20 : 12)), scale > 0 else { continue }
            var one = Track(scale: scale)
            if let e = child(b, t.body, "edts", "elst"), let n = u32(b, e.lowerBound + 4) {
                let wide = long(b, e), step = wide ? 20 : 12
                for k in 0..<min(Int(n), 16) {
                    let at = e.lowerBound + 8 + k * step
                    guard at + step <= e.upperBound, let length = wide ? i64(b, at) : u32(b, at).map(Int64.init),
                          let from = wide ? i64(b, at + 8) : u32(b, at + 4).map({ Int64(Int32(bitPattern: $0)) }) else { break }
                    guard from == -1 else { one.media = min(max(from, 0), 1 << 40); break }
                    // 一天以内才当真
                    let seconds = Double(length) / Double(movie)
                    if seconds > 0, seconds < 86_400 { one.empty += Int64((seconds * Double(scale)).rounded()) }
                }
            }
            out[id] = one
        }
        return out
    }

    /// 去掉编辑列表里开头空着的那一条：续播时播放器同时要 init 和半中间的一段，拿到的 init 就写着那一次的起点；
    /// 时间都由我们来加，留着它，往回跳时要减成负的。腾出来的地方填一个 free，总长不变
    fileprivate static func plain(_ b: inout [UInt8]) {
        guard let moov = child(b, 0..<b.count, "moov") else { return }
        for t in inside(b, moov) where t.type == "trak" {
            guard let edts = child(b, t.body, "edts"), let e = child(b, edts, "elst"), e.lowerBound == edts.lowerBound + 8, e.upperBound == edts.upperBound,
                  let n = u32(b, e.lowerBound + 4), n > 1 else { continue }
            let step = long(b, e) ? 20 : 12, at = e.lowerBound + 8
            guard e.count == 8 + Int(n) * step, (long(b, e) ? i64(b, at + 8) : u32(b, at + 4).map { Int64(Int32(bitPattern: $0)) }) == -1 else { continue }
            func put(_ v: Int, _ i: Int) { for k in 0..<4 { b[i + k] = UInt8(truncatingIfNeeded: v >> ((3 - k) * 8)) } }
            b.replaceSubrange(at..<(e.upperBound - step), with: Array(b[(at + step)..<e.upperBound]))
            put(edts.count + 8 - step, edts.lowerBound - 8)
            put(e.count + 8 - step, e.lowerBound - 8)
            put(Int(n) - 1, e.lowerBound + 4)
            put(step, e.upperBound - step)
            b.replaceSubrange((e.upperBound - step + 4)..<e.upperBound, with: Array("free".utf8) + [UInt8](repeating: 0, count: step - 8))
        }
    }

    /// moof 里每条轨从哪一刻起。r 带着 moof 自己的头
    fileprivate static func times(_ b: [UInt8], _ r: Range<Int>) -> [(track: UInt32, time: Int64)] {
        fragments(b, r).compactMap { f in value(b, f.tfdt).map { (f.track, $0) } }
    }

    private static func fragments(_ b: [UInt8], _ r: Range<Int>) -> [(track: UInt32, tfdt: Range<Int>)] {
        guard let head = box(b, r.lowerBound)?.head else { return [] }
        return inside(b, (r.lowerBound + head)..<r.upperBound).filter { $0.type == "traf" }.compactMap { t in
            guard let tfhd = child(b, t.body, "tfhd"), let id = u32(b, tfhd.lowerBound + 4), let tfdt = child(b, t.body, "tfdt") else { return nil }
            return (id, tfdt)
        }
    }

    private static func value(_ b: [UInt8], _ tfdt: Range<Int>) -> Int64? {
        guard tfdt.count >= (long(b, tfdt) ? 12 : 8) else { return nil }
        return long(b, tfdt) ? i64(b, tfdt.lowerBound + 4) : u32(b, tfdt.lowerBound + 4).map(Int64.init)
    }

    /// moof 里的 tfdt、sidx 里的最早时间，加上那条轨该加的。写不下（老的 32 位）就不动
    fileprivate static func move(_ b: inout [UInt8], _ r: Range<Int>, _ shift: [UInt32: Int64]) {
        func add(_ by: Int64, at: Int, wide: Bool) {
            guard let old = wide ? i64(b, at) : u32(b, at).map(Int64.init) else { return }
            let (new, over) = old.addingReportingOverflow(by)
            guard !over, new >= 0, wide || new <= Int64(UInt32.max) else { return }
            for k in 0..<(wide ? 8 : 4) { b[at + k] = UInt8(truncatingIfNeeded: new >> Int64(((wide ? 8 : 4) - 1 - k) * 8)) }
        }
        if box(b, r.lowerBound)?.type == "sidx" {
            // 版本和标志、轨、刻度、最早时间。刻度和那条轨的一样（ffmpeg 写的）
            let at = r.lowerBound + 8
            guard r.count >= 32, let id = u32(b, at + 4), let by = shift[id] else { return }
            return add(by, at: at + 12, wide: b[at] == 1)
        }
        for f in fragments(b, r) {
            if let by = shift[f.track], value(b, f.tfdt) != nil { add(by, at: f.tfdt.lowerBound + 4, wide: long(b, f.tfdt)) }
        }
    }
}
