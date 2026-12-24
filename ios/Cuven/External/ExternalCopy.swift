import Foundation

/// 下载在本机的一部外接影片：原文件一截一截存着（Precache 的目录里），旁边一份清单（film.json）。
///
/// 清单只记文件有多大、怎么切的、认得出换没换过的两个记号、旁边的字幕；地址、口令一律不写：接着下时按路径重新问（ExternalStore.locate）。
/// 放的时候照清单把几截接起来读，不碰服务器
struct ExternalCopy: Codable, Equatable, Sendable {
    struct Subtitle: Codable, Equatable, Sendable {
        /// 内容在哪个文件里（相对这部影片的目录）。没取到的，那儿就没有文件
        var file: String
        var ext: String
        var lang: String?
        var name: String?
        var forced = false
        var isDefault = false
    }

    /// 一截：从 from 起、到 to 为止（不含）。文件名就是位置：「<version>/0-33554432.bin」
    struct Piece: Equatable, Sendable {
        var version: String
        var from: Int64
        var to: Int64

        var length: Int64 { to - from }
        var rel: String { "\(version)/\(from)-\(to).bin" }

        init(version: String, from: Int64, to: Int64) {
            self.version = version; self.from = from; self.to = to
        }

        init?(_ rel: String) {
            let parts = rel.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, parts[1].hasSuffix(".bin") else { return nil }
            let ends = parts[1].dropLast(4).split(separator: "-", omittingEmptySubsequences: false)
            guard ends.count == 2, let a = Int64(ends[0]), let b = Int64(ends[1]), a >= 0, b > a else { return nil }
            self.init(version: String(parts[0]), from: a, to: b)
        }
    }

    /// Cuven 在线找来的中文字幕，下完了也存一份（没有网也有）：内容在 file 里，旁边记着语言、名字
    struct Found: Codable, Equatable, Sendable {
        static let file = "subs/online.vtt", note = "subs/online.json"
        var lang: String
        var label: String

        static func load(in dir: URL) -> Found? {
            guard FileManager.default.fileExists(atPath: dir.appendingPathComponent(file).path),
                  let d = try? Data(contentsOf: dir.appendingPathComponent(note)) else { return nil }
            return try? JSONDecoder().decode(Found.self, from: d)
        }

        func save(_ text: Data, in dir: URL) {
            let at = dir.appendingPathComponent(Self.file)
            try? FileManager.default.createDirectory(at: at.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard (try? text.write(to: at, options: .atomic)) != nil, let d = try? JSONEncoder().encode(self) else { return }
            try? d.write(to: dir.appendingPathComponent(Self.note), options: .atomic)
        }
    }

    static let list = "film.json"

    /// 几截放在这个名字的目录里：服务器上换了一份，它就变，两份的内容混不到一起
    var version: String
    var size: Int64
    /// 一截多大
    var piece: Int64
    /// 服务器给的记号（ETag、Last-Modified）；没给的、靠不住的是 nil
    var etag: String?
    var modified: String?
    var container: String
    /// 整部的时长（秒）
    var duration: Double?
    /// Emby / Jellyfin：条目编号、媒体源编号，报进度用
    var item: String?
    var source: String?
    /// 片库里列着的那个条目（ExternalStream.entry）；以前下载的没有
    var entry: String?
    var subtitles: [Subtitle] = []

    init(size: Int64, etag: String? = nil, modified: String? = nil, container: String, piece: Int64? = nil) {
        self.size = size
        self.etag = Self.plain(etag)
        self.modified = Self.plain(modified)
        self.container = container
        // 大的切得大一点：百来 GB 的原盘也就一千多截
        self.piece = piece ?? (size > 8 << 30 ? 64 << 20 : 32 << 20)
        version = ExternalPath.hash("\(size)|\(self.etag ?? "")|\(self.modified ?? "")")
    }

    var pieces: [Piece] {
        stride(from: Int64(0), to: size, by: Int(piece)).map { Piece(version: version, from: $0, to: min(size, $0 + piece)) }
    }

    // MARK: 存、读清单

    static func load(in dir: URL) -> ExternalCopy? {
        guard let d = try? Data(contentsOf: dir.appendingPathComponent(list)), let c = try? JSONDecoder().decode(ExternalCopy.self, from: d),
              c.size > 0, c.piece > 0 else { return nil }
        return c
    }

    func save(in dir: URL) -> Bool {
        guard let d = try? JSONEncoder().encode(self) else { return false }
        return (try? d.write(to: dir.appendingPathComponent(Self.list), options: .atomic)) != nil
    }

    /// 一截不少，每一截都是该有的那么长
    func isWhole(in dir: URL) -> Bool { pieces.allSatisfy { has($0, in: dir) } }

    func has(_ p: Piece, in dir: URL) -> Bool { Self.length(dir.appendingPathComponent(p.rel)) == p.length }

    private static func length(_ url: URL) -> Int64? {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value
    }

    // MARK: 片头、片尾、章节

    /// 服务器上的标记也存在旁边：没有网也跳得了片头。说没有的是空的一份
    private static let note = "marks.json"

    static func hasMarks(in dir: URL) -> Bool { FileManager.default.fileExists(atPath: dir.appendingPathComponent(note).path) }

    static func marks(in dir: URL) -> [ExternalChapter] {
        (try? Data(contentsOf: dir.appendingPathComponent(note))).flatMap { try? JSONDecoder().decode([ExternalChapter].self, from: $0) } ?? []
    }

    func keep(marks: [ExternalChapter], in dir: URL) {
        if let d = try? JSONEncoder().encode(marks) { try? d.write(to: dir.appendingPathComponent(Self.note), options: .atomic) }
    }

    // MARK: 还是不是那一份

    /// 两个记号，两边都给了的里头有一个对得上就是同一份：放在几台机器上的，ETag 常常各给各的，日期还是一样的
    func same(etag: String?, modified: String?) -> Bool {
        let both = [(self.etag, Self.plain(etag)), (self.modified, Self.plain(modified))].filter { $0.0 != nil && $0.1 != nil }
        return both.isEmpty || both.contains { $0.0 == $0.1 }
    }

    /// W/"…" 只是说「内容差不多」：这里当一样的看
    private static func plain(_ s: String?) -> String? {
        guard var v = s?.trimmingCharacters(in: .whitespaces) else { return nil }
        if v.hasPrefix("W/") { v = String(v.dropFirst(2)) }
        return v.isEmpty ? nil : v
    }

    enum Verdict { case ok, wrong, changed }

    /// 下来的这一截收不收：206、整个文件还是那么大、位置对、一个字节不差；整部只有一截的，200 也行。
    /// changed：服务器上那份换过了（大小或者记号对不上）。
    /// 起点往后挪了的也收：系统自己断了接着下时，报的是后面那一小截的位置；长度对得上，内容就是齐的
    func check(_ p: Piece, status: Int, bytes: Int64, header: (String) -> String?) -> Verdict {
        guard p.version == version, status == 206 || (status == 200 && p.from == 0 && p.to == size) else { return .wrong }
        let r = Self.range(header("Content-Range"))
        if let total = r?.total, total != size { return .changed }
        guard same(etag: header("ETag"), modified: header("Last-Modified")) else { return .changed }
        guard bytes == p.length else { return .wrong }
        if status == 200 { return .ok }
        guard let r, r.total == size, r.to == p.to, r.from >= p.from, r.from < p.to else { return .wrong }
        return .ok
    }

    /// 「bytes 0-99/1000」→ 0、100（不含）、1000；总长没说的（*）是 nil
    static func range(_ header: String?) -> (from: Int64, to: Int64, total: Int64?)? {
        guard let v = header?.lowercased().trimmingCharacters(in: .whitespaces), v.hasPrefix("bytes") else { return nil }
        let parts = v.dropFirst(5).split(separator: "/", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2 else { return nil }
        let ends = parts[0].split(separator: "-", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard ends.count == 2, let a = Int64(ends[0]), let b = Int64(ends[1]), a >= 0, b >= a else { return nil }
        return (a, b + 1, Int64(parts[1]))
    }

    // MARK: 放

    /// 从本机放时用的：地址是清单本身（ExternalFileReader 认得），字幕是存在旁边的那几份，不用问服务器
    func stream(in dir: URL) -> ExternalStream {
        var s = ExternalStream(url: dir.appendingPathComponent(Self.list), container: container, size: size)
        s.subtitles = subtitles.compactMap { t in
            let u = dir.appendingPathComponent(t.file)
            guard FileManager.default.fileExists(atPath: u.path) else { return nil }
            return ExternalStreamSubtitle(url: u, ext: t.ext, lang: t.lang, name: t.name, forced: t.forced, isDefault: t.isDefault)
        }
        if let f = Found.load(in: dir) {
            s.subtitles.append(ExternalStreamSubtitle(url: dir.appendingPathComponent(Found.file), ext: "vtt", lang: f.lang, name: f.label, isOnline: true))
        }
        (s.item, s.source, s.duration, s.entry, s.playSession) = (item, source, duration, entry, ExternalStream.newSession())
        s.chapters = Self.marks(in: dir)
        return s
    }

    /// 跨几截的接起来，过了文件尾的不算。哪一截没了、短了：notFound
    func read(_ range: Range<Int64>, in dir: URL) throws -> Data {
        var at = max(0, range.lowerBound), out = Data()
        let end = min(range.upperBound, size)
        if at < end { out.reserveCapacity(Int(end - at)) }
        while at < end {
            let from = at / piece * piece, p = Piece(version: version, from: from, to: min(size, from + piece)), n = Int(min(end, p.to) - at)
            guard let f = try? FileHandle(forReadingFrom: dir.appendingPathComponent(p.rel)) else { throw ExternalError.notFound }
            defer { try? f.close() }
            guard (try? f.seek(toOffset: UInt64(at - from))) != nil, let d = try? f.read(upToCount: n), d.count == n else { throw ExternalError.notFound }
            out.append(d)
            at += Int64(n)
        }
        return out
    }
}
