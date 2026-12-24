import AVFoundation
import Foundation
import VideoToolbox

/// 外接影片怎么放：从用户自己的服务器读过来，在本机换成播放器认得的样子，经本机代理（PrecacheServer 的 /e/<令牌>/）交给播放器。
///
/// · MKV：边读边改装成 fMP4 的 HLS（ExternalReel + Remux/），DTS、TrueHD 这类音轨在本机转成 AC-3；
/// · MP4 / MOV：原样转，只修文件头里的几个标记；
/// · 别的（Engine/）：TS、M2TS 里的 H.264、HEVC 和 MKV 一样只换封装；AVI、WMV、RMVB、VOB、VC-1、MPEG-2… 在本机解出来，用手机的硬件重新编码；
/// · 本机放不了的（没有 AV1 解码器的机型、解不动的…）：Emby / Jellyfin 请那台服务器转码（ExternalRelay），WebDAV 只能说不支持。
///
/// 下载好了的（Precache）从本机那一份放，不问服务器；读的时候走的还是这一套。
/// 一部片子一个会话。自动恢复、换兼容档时接着用原来的：索引、刚读过的几段都还在
@MainActor
final class ExternalPlayback {
    static let shared = ExternalPlayback()

    struct Ready {
        var url: URL
        var isHLS: Bool
        var video: HLSVideoInfo?
        /// 那台服务器转码出来的
        var converted: Bool
        /// 下载在本机的那一份
        var local = false
        /// 有翻成中文的那条字幕（ExternalGloss）：播放器自己少往前要一点，字幕晚些来要，等得到定稿
        var glossed = false
    }

    @MainActor
    private final class Session {
        let key: String
        let path: String
        let token: String
        let reel: ReelService
        /// 令牌后面的那一截
        let entry: String
        let isHLS: Bool
        let video: HLSVideoInfo?
        let converted: Bool
        var opened: ExternalStore.Opened
        /// 报进度的：令牌作废、重新登录过的，换成新的那个
        var client: EmbyClient?

        var used = Date()
        var position = 0.0
        /// 播放器量出来的片长
        var length: Double?
        /// 这一次什么时候开始放的
        var began = Date()
        /// 放完报过了：从这儿往后的不再报（关播放器、换下一集时还会来一次，服务器会多记一次播放）。人拖回去重看，才算新的一次
        var over: Double?
        /// 停了已经告诉过服务器
        var told = false
        /// 服务器的主人把它停掉了
        var ended = false
        /// 在哪个网络上打开的（ExternalNet.mark）
        let net = ExternalStore.shared.trips.net
        /// 刚停下来、报上去以后叫一声别的设备（CloudNudge）：它们去这台服务器上重看一眼
        var calls = false
        var paused = false
        /// 正在放的是服务器上的第几条音轨、字幕（-1 = 关着）；对不准的是 nil
        var sound: Int?
        var text: Int?
        var reported = Date.distantPast
        /// 报进度一条接一条发：后发的不会先到
        var sending: Task<Void, Never>?
        /// 还有几条没发完
        var unsent = 0
        /// 详情页上先打开着、还没人点播放的（见 ready）：打开花了多久。点了才算放过
        var unseen: (film: ExternalFilm?, took: TimeInterval)?

        init(key: String, path: String, token: String, reel: ReelService, entry: String, isHLS: Bool, video: HLSVideoInfo?,
             converted: Bool, opened: ExternalStore.Opened) {
            self.key = key; self.path = path; self.token = token; self.reel = reel; self.entry = entry
            self.isHLS = isHLS; self.video = video; self.converted = converted; self.opened = opened
            client = opened.client
        }
    }

    private var sessions: [Session] = []
    private var opening: [String: Task<Session, Error>] = [:]

    /// 详情页上正先打开着的那一份
    @MainActor
    private final class Early {
        let path: String
        let job: Task<Session, Error>
        /// 人已经点了播放，等着它：离开那一页也不停
        var wanted = false
        init(_ path: String, _ job: Task<Session, Error>) { self.path = path; self.job = job }
    }
    private var early: Early?
    /// 关掉播放器加一：那以后才打开好的不要了
    private var round = 0
    /// 正在报进度的那一部
    private var reporting: Session?
    /// 正在放、往前多读着的那一部（ExternalAhead）
    private var followed: Session?
    /// 请服务器转码的那一部停着时隔一会儿招呼一声，不然它一分钟就把转码停了
    private var pinging: Task<Void, Never>?

    /// 服务器转码的那一部，人在菜单里选了别的音轨（路径、第几条）。播放器核对过真的选了，叫 choose，再重新接一次
    var onSound: ((String, Int) -> Void)?
    /// 服务器的主人把正在放的这一部停掉了
    var onEnded: ((String, ExternalError) -> Void)?
    /// 影片的内容还在网上，正请系统下到这台设备（true）；下完了、不等了（false）
    var onFetching: ((String, Bool) -> Void)?

    /// 哪台服务器、哪条线路，在哪个网络上一秒只来得了几个字节（ease）。二十分钟里再放那上面的大片子，一打开就请它压小，不用又卡三回；网好了就忘掉（isBack）
    private var slow: (server: String, base: String, net: String?, pace: Double, at: Date)?
    /// 那台服务器答应压的一份，等播放器重新打开时来拿
    private var granted: (path: String, cap: Int, master: URL, at: Date)?
    /// 答应了、可是转得比放得还慢的服务器：这次打开 App 不再请它压
    private var weak: Set<String> = []
    /// 哪台服务器把哪种 HDR 压成普通画面，颜色对不对（ExternalShade 看过的）。杜比视界和 HDR10 它走的不是一条路，各记各的
    private var shades: [String: Bool] = [:]

    private init() { Task.detached(priority: .utility) { ExternalAhead.sweep() } }

    // MARK: 往前多读

    /// 只有正在放的这一部往前多读；换了片、关了、放完了，前一部的马上丢掉
    private func follow(_ s: Session?) {
        guard s !== followed else { return }
        (followed?.reel as? ExternalReel)?.follow(false)
        followed = s
        if let net = NetworkAuto.shared.currentPath { ExternalAhead.thrifty = Self.thrifty(net) }
        (s?.reel as? ExternalReel)?.follow(true)
    }

    /// 要放这一部了：前一部的不再收，把网让给它
    func turn(to path: String) { if let f = followed, f.path != path { follow(nil) } }

    /// 少存一些：按流量计费、低数据模式；「网络速度」自己调到了省流量那一档的
    private static func thrifty(_ p: NetworkPath) -> Bool { p.metered || p.constrained || !NetworkSpeed.isAuto && NetworkSpeed.current < 25 }

    /// 换了网络、断了、又连上了（NetworkAuto）
    func networkChanged(_ p: NetworkPath) {
        ExternalAhead.thrifty = Self.thrifty(p)
        guard let a = (followed?.reel as? ExternalReel)?.ahead else { return }
        Perf.log("external: \(p.online ? "online" : "offline")\(ExternalAhead.thrifty ? ", metered" : ""), \(Int(a.reserve)) s read ahead")
        if p.online { a.wake() }
    }

    /// 没有网也还有的放：手上往前读着的还够一阵
    func hasReserve(_ path: String) -> Bool { reserve(path) ?? 0 > 20 }

    /// 往前多读着、存在本机的还有几秒（播放器自己缓冲的在外）。没在放、不多存的是 nil
    func reserve(_ path: String) -> Double? { followed?.path == path ? (followed?.reel as? ExternalReel)?.ahead.reserve : nil }

    // MARK: 打开

    /// convert：请那台服务器转码；fresh：从头重开（连接坏了、地址过期了）；local：有下载好的就放它（放不了时换成 false 再来）
    func open(_ path: String, name: String, convert: Bool = false, fresh: Bool = false, local: Bool = true) async throws -> Ready {
        let key = convert ? path + "#convert" : local ? path : path + "#remote"
        if let old = sessions.first(where: { $0.key == key }), fresh || isStray(old) { end(old) }
        let s: Session
        if let have = sessions.first(where: { $0.key == key }) {
            s = have
        } else if !fresh, key == path, let got = await waited(path) {
            s = got
        } else {
            let job = opening[key] ?? Task { try await ExternalCloud.shared.noting(.play, path, failures: true) { try await self.first(path, name: name, key: key, convert: convert, local: local) } }
            opening[key] = job
            defer { if opening[key] == job { opening[key] = nil } }
            s = try await job.value
        }
        s.used = Date()
        seen(s)
        // 端口可能换过（代理在后台被系统收了又重开）：每次按现在的拼
        guard let port = await PrecacheServer.shared.start(), let url = URL(string: "http://127.0.0.1:\(port)/e/\(s.token)/\(s.entry)") else {
            throw URLError(.cannotLoadFromNetwork)
        }
        return Ready(url: url, isHLS: s.isHLS, video: s.video, converted: s.converted, local: s.opened.stream.url?.isFileURL == true, glossed: (s.reel as? ExternalReel)?.gloss != nil)
    }

    /// 先打开着的、关了还留着的，这会儿里出了门、换了线路：手上还是原来那条，多半不通了，等它一次次超时要好久。
    /// 正在放的不为这个重开：还读得到的接着读
    private func isStray(_ s: Session) -> Bool { s !== reporting && s !== followed && hasMoved(s) }

    /// 正在放的断了要重新接：打开以后换过网络、换过线路的，原来那条不用再试
    func hasMoved(_ path: String) -> Bool { sessions.filter { $0.path == path }.max { $0.used < $1.used }.map { hasMoved($0) } ?? false }

    /// 下载好的、「文件」里的、朋友分享来的和线路没有关系
    private func hasMoved(_ s: Session) -> Bool {
        let o = s.opened
        guard o.http.disk == nil, o.http.loan == nil, o.stream.url?.isFileURL != true else { return false }
        if let then = s.net, let now = ExternalStore.shared.trips.net, then != now { return true }
        return ExternalStore.shared.server(ExternalPath.server(of: s.path)).map { ExternalBusy.origin($0.base) != o.http.origin } ?? false
    }

    /// 下一集先打开好：自动接下一集时不用再等
    func prepare(_ path: String, name: String) {
        guard !sessions.contains(where: { $0.path == path }) else { return }
        Task { _ = try? await open(path, name: name) }
    }

    // MARK: 先打开着

    /// 在详情页上停了一下：把「播放」要放的那一份先打开好（问地址、读文件头、建索引、找字幕），点下去直接开播。
    /// 只读几百 KB，也不跟服务器说在放。一次只留一份，换一部就收掉上一部；页面离开时还没开好的停下。
    /// 蜂窝、个人热点上只备 MKV（makesEarly）。这几种不做：开了低数据模式；正在放着、正在打开别的；朋友分享来的（流量算在云端）；下载好了的（本来就快）；
    /// Plex 的（先问让不让放，就占着它的带宽了）；服务器自己还没探过的（.strm：一问播放信息，它就要去把整个文件探一遍）、刚说过太忙的；要它转码的、要引擎先试解一段的（见 make）
    func ready(_ path: String, name: String) async {
        guard reporting == nil, opening.isEmpty, early?.path != path, !sessions.contains(where: { $0.path == path }),
              let net = NetworkAuto.shared.currentPath, net.online, !net.constrained,
              let s = ExternalStore.shared.server(ExternalPath.server(of: path)), s.kind != .plex, !ExternalShare.shared.isBorrowed(path), ExternalStore.shared.isProbed(path),
              ExternalBusy.recent(ExternalBusy.origin(s.base)) == nil, await ExternalStore.shared.kept(path) == nil, !Task.isCancelled else { return }
        early?.job.cancel()
        for s in sessions where s.unseen != nil { end(s) }
        let e = Early(path, Task { try await self.make(path, name: name, key: path, convert: false, ahead: true) })
        early = e
        _ = await withTaskCancellationHandler { try? await e.job.value } onCancel: { Task { @MainActor in if !e.wanted { e.job.cancel() } } }
        if early === e { early = nil }
    }

    /// 先备哪几种：本机直接换封装的、原样放的。按流量计费的网上只有 MKV：它的索引几百 KB；MP4 的文件头长片有好几 MB，不看就白下了
    private static func makesEarly(_ container: String, metered: Bool) -> Bool {
        (metered ? ["mkv", "webm"] : ["mkv", "webm", "mp4", "m4v", "mov"]).contains(container.lowercased())
    }

    /// 点下去的正是先打开着的那一份，还差一点：等它开完。没开成是 nil，照平常再开一遍
    private func waited(_ path: String) async -> Session? {
        guard let e = early, e.path == path else { return nil }
        e.wanted = true
        guard let s = try? await e.job.value, sessions.contains(where: { $0 === s }) else { return nil }
        return s
    }

    /// 先打开着的那一份，现在真的放了：平常打开时记的那几样补上（时间记的还是那台服务器真花的）
    private func seen(_ s: Session) {
        guard let u = s.unseen else { return }
        s.unseen = nil
        ExternalStore.shared.took(s.path)
        ExternalCloud.shared.played(s.path, s.opened.stream, u.film, since: Date(timeIntervalSinceNow: -u.took))
    }

    /// 本机放不了时，那台服务器能不能转码。没说不行的先当能：真要转时才去问
    func canConvert(_ path: String) -> Bool {
        sessions.contains { $0.path == path && !$0.converted && $0.opened.stream.mayConvert }
    }

    /// 出错是不是因为服务器忙（429、5xx）：什么码、它要人等几秒。放着放着断的，error 只说本机代理没给，看刚才记下的
    func busy(_ path: String, _ error: Error?) -> (code: Int, wait: Double?)? {
        // 朋友分享来的，是从房间服务取的
        guard let id = ExternalPath.server(of: path),
              let base = ExternalShare.shared.isBorrowed(path) ? Backend.watchBase : ExternalStore.shared.servers.first(where: { $0.id == id })?.base else { return nil }
        let noted = ExternalBusy.recent(ExternalBusy.origin(base))
        guard let e = error as? ExternalError else { return noted }
        guard case .server(let c) = e else { return nil }
        return (c, noted?.code == c ? noted?.wait : nil)
    }

    /// 下载好的先放本机那一份。它打不开（这台设备放不了这种格式、文件坏了）再找服务器要；服务器也不行，说的是本机那一份的错
    private func first(_ path: String, name: String, key: String, convert: Bool, local: Bool) async throws -> Session {
        guard local, !convert, let kept = await ExternalStore.shared.kept(path) else { return try await make(path, name: name, key: key, convert: convert) }
        do {
            let s = try await make(path, name: name, key: key, convert: false, kept: kept)
            // 下完时没存上在线字幕的（那会儿没有网、还没找好）：开播稳了再补
            if !kept.stream.subtitles.contains(where: \.isOnline) {
                Task {
                    try? await Task.sleep(for: .seconds(20))
                    await ExternalStore.shared.keepOnline(path)
                }
            }
            return s
        } catch {
            guard !Task.isCancelled, let s = try? await make(path, name: name, key: key, convert: false) else { throw error }
            return s
        }
    }

    /// ahead：详情页上先打开的（ready）。只开本机直接换封装、原样放的那几种；别的不碰，点了再说
    private func make(_ path: String, name: String, key: String, convert: Bool, kept: ExternalStore.Opened? = nil, ahead: Bool = false) async throws -> Session {
        let mine = round, t0 = Date()
        var opened: ExternalStore.Opened
        if let kept { opened = kept } else if ahead { opened = try await ExternalStore.shared.open(path, name: name, ahead: true) } else {
            // 服务器还没探过的（.strm）：问播放信息要等它把文件探一遍，好几秒。这会儿先自己把索引建好，两件事并着做
            let warm = convert ? nil : ExternalStore.shared.unprobed(path).map { raw in
                Task { if let f = try? await ExternalFileReader.open(http: raw.http, url: raw.url, headers: raw.headers) { _ = try? await ExternalIndexCache.index(path, f, modified: raw.modified) } }
            }
            defer { warm?.cancel() }
            opened = try await ExternalShare.shared.open(path, name: name)
            if let warm { _ = await ExternalOnline.value(of: warm, within: 3) }
        }
        if ahead, opened.stream.isList || opened.stream.url == nil || !Self.makesEarly(opened.stream.container, metered: NetworkAuto.shared.currentPath?.metered == true)
            || cap(path, opened.stream) != nil { throw ExternalError.cancelled }
        // 网速撑不住原画的：服务器刚答应压的那一份，或者这条线路刚才就撑不住这么大的
        var eased: URL?
        if kept == nil, !opened.stream.isList {
            if let g = granted, g.path == path, Date().timeIntervalSince(g.at) < 30 { (eased, opened.stream.cap) = (g.master, g.cap) }
            else if let c = cap(path, opened.stream) {
                if let u = (try? await opened.stream.convert?.eased(c)) ?? nil { (eased, opened.stream.cap) = (u, c) } else if !Task.isCancelled { slow = nil }
            }
            granted = nil
        }
        let token = PrecacheServer.newToken()
        let s: Session
        var film: ExternalFilm?
        // 下载时连在线字幕一起存了的、没有网的，不去问；放本机那一份时本来马上就开，少等一会儿
        let online = opened.stream.subtitles.contains { $0.isOnline } || ExternalMore.shared.isExtra(path) || NetworkAuto.shared.currentPath?.online == false ? nil : ExternalStore.shared.online(path, opened)
        if kept != nil { online?.patience = 1.5 }
        if let online { ExternalNotes.recall(path, opened, online) }
        // 是综艺的，没有中文字幕就翻。和打开文件同时问，谁也不等谁
        let glossing = Task { await ExternalStore.shared.gloss(path, opened, name: name) }
        if eased != nil {
            Perf.log("external: asking the server for \(opened.stream.cap ?? 0) bps")
        } else if !convert, opened.stream.isList, let list = opened.stream.url {
            if await Self.isPlaylist(list, opened) {
                async let beside = ExternalSubtitles.prepare(opened.stream, files: opened.client == nil, inside: false, http: opened.http)
                async let found = online?.lines(nil) ?? []
                let relay = ExternalRelay(http: opened.http, master: list, headers: opened.stream.headers, token: token, single: false,
                                          subtitles: ExternalSubtitles.add(await found, from: online, to: await beside, inside: []), duration: opened.stream.duration,
                                          chapters: opened.stream.chapters, list: true, gloss: await ExternalGloss.take(glossing, online, duration: opened.stream.duration ?? 0, within: 1))
                return try await keep(Session(key: key, path: path, token: token, reel: relay, entry: "master.m3u8", isHLS: true, video: nil, converted: false, opened: opened), mine, t0)
            }
            guard await opened.stream.converts() else { throw ExternalError.unreachable }
            Perf.log("external: the playlist can't be read, asking the server to convert")
        } else if !convert, opened.stream.url != nil {
            do {
                film = try await Self.read(path, opened, online, glossing)
            } catch let e as ExternalError {
                // 真的给转才算：不给的，说的是本机放不了
                guard !ahead, case .unsupported(let why) = e, await opened.stream.converts() else { throw e }
                Perf.log("external: \(why), asking the server to convert")
            }
        }
        if let film {
            let v = film.video
            s = Session(key: key, path: path, token: token, reel: film.reel, entry: film.entry, isHLS: film.isHLS,
                        video: HLSVideoInfo(codecs: v.codecs, range: v.range, width: v.width, height: v.height, dvProfile: v.dvProfile),
                        converted: false, opened: opened)
        } else {
            if eased == nil { eased = try await opened.stream.master() }
            guard var master = eased else { throw ExternalError.unsupported(opened.stream.container) }
            // 首选的语言不是服务器挑的那条：直接要那一条，免得开了又换
            if let want = Self.preferred(opened.stream.sounds, now: EmbyClient.sound(in: master)), let c = opened.client,
               let other = try? await c.converted(opened.stream, sound: want, at: 0) { master = other }
            // 报进度时按「在转码」报
            opened.stream.url = nil
            opened.stream.transcode = master
            async let beside = ExternalSubtitles.prepare(opened.stream, files: opened.client == nil, inside: true, http: opened.http)
            async let found = online?.lines(nil) ?? []
            let relay = ExternalRelay(http: opened.http, master: master, headers: opened.stream.access, token: token, single: AVPlayer.eligibleForHDRPlayback,
                                      subtitles: ExternalSubtitles.add(await found, from: online, to: await beside, inside: []), duration: opened.stream.duration,
                                      chapters: opened.stream.chapters, sounds: opened.client == nil ? [] : opened.stream.sounds, sound: EmbyClient.sound(in: master),
                                      gloss: await ExternalGloss.take(glossing, online, duration: opened.stream.duration ?? 0, within: 1))
            listen(relay, path)
            s = Session(key: key, path: path, token: token, reel: relay, entry: "master.m3u8", isHLS: true, video: nil, converted: true, opened: opened)
        }
        return try await keep(s, mine, t0, film, ahead: ahead)
    }

    private func keep(_ s: Session, _ mine: Int, _ t0: Date, _ film: ExternalFilm? = nil, ahead: Bool = false) async throws -> Session {
        guard mine == round, !Task.isCancelled else {
            await s.reel.close()
            throw ExternalError.cancelled
        }
        Perf.log("external: \(s.opened.stream.url?.isFileURL == true ? "downloaded, " : "")\(s.converted ? "server conversion" : s.isHLS ? "repackaged" : "original") ready in \(Perf.ms(since: t0)) ms\(s.video.map { " (\($0.summary))" } ?? "")")
        // 详情页上先打开着的不先翻：额度是大家的，不为没点播放的花
        if ahead { s.unseen = (film, Date().timeIntervalSince(t0)) }
        else if s.opened.stream.url?.isFileURL != true { ExternalCloud.shared.played(s.path, s.opened.stream, film, since: t0) }
        PrecacheServer.shared.mount(s.reel, token: s.token)
        sessions.append(s)
        // 上一集、这一集、下一集
        while sessions.count > 3, let old = sessions.filter({ $0 !== reporting && $0 !== s }).min(by: { $0.used < $1.used }) { end(old) }
        return s
    }

    /// 正在放的这一份是怎么打开的（补问片头、章节时要；ExternalParts）
    func opened(_ path: String) -> ExternalStore.Opened? { sessions.filter { $0.path == path }.max { $0.used < $1.used }?.opened }

    // MARK: 网速撑不住原画（ExternalEase）

    /// 现在放的这一份，平均一秒要几个字节。只管自己的 Emby、Jellyfin、Plex：朋友分享来的、文件夹、WebDAV 的是 nil，照旧只换线路
    func need(_ path: String) -> Double? {
        guard ExternalStore.shared.server(ExternalPath.server(of: path))?.kind.isMediaServer == true, !ExternalShare.shared.isBorrowed(path) else { return nil }
        return opened(path)?.stream.need
    }
    /// 从它那台服务器一共收了多少
    func received(_ path: String) -> Int64? { opened(path)?.http.received }
    /// 是不是请服务器压小了的
    func isEased(_ path: String) -> Bool { opened(path)?.stream.cap != nil }
    /// 压小了的那一份卡，是那台服务器转不过来，不是网慢
    func isLate(_ path: String) -> Bool { isEased(path) && (sessions.filter { $0.path == path }.max { $0.used < $1.used }?.reel as? ExternalRelay)?.isLate == true }

    /// 压小了的那一份放不了：收掉它，往后也不压了，重新打开的是原来的。late：是它转不过来，别的片子也不请它压了
    func uneased(_ path: String, late: Bool = false) {
        if late, let id = ExternalPath.server(of: path) { weak.insert(id) }
        slow = nil
        granted = nil
        for s in sessions where s.path == path { end(s) }
    }

    /// 正在放的这一部，一秒只来得了 pace 个字节：请那台服务器压小一点。答应了是 true，播放器从头重开，拿到的就是那一份；
    /// 不让压、压了也没用、压完颜色不对的是 false，接着放原来的
    func ease(_ path: String, pace: Double, at position: Double = 0) async -> Bool {
        let job = Task<Bool, Error> { await asked(path, pace, position) }
        if let done = try? await ExternalStore.first(job, within: 25) { return done }
        // 它一直不回话：播放器等着的这会儿看门狗停着，断了也没人去接，不能一直等
        job.cancel()
        return false
    }

    private func asked(_ path: String, _ pace: Double, _ position: Double) async -> Bool {
        guard let id = ExternalPath.server(of: path), let server = ExternalStore.shared.server(id), let s = sessions.filter({ $0.path == path }).max(by: { $0.used < $1.used }) else { return false }
        slow = (id, server.base, ExternalStore.shared.trips.net, pace, Date())
        let f = s.opened.stream, key = Self.shade(id, f)
        guard let cap = cap(path, f, looked: false), f.hdr == false || shades[key] != false else { return false }
        // 本来就在转码的，慢的是它转得慢：线路没量出来，别的片子不照这个压
        if (s.reel as? ExternalRelay)?.isLate == true { slow = nil }
        // 早早备好的下一集是照原画开的：到时候重新开
        for o in sessions where o !== s && o !== reporting && ExternalPath.server(of: o.path) == id { end(o) }
        guard let master = (try? await f.convert?.eased(cap)) ?? nil else {
            // 它不肯的，别的片子也不一打开就问：真卡了再说
            slow = nil
            return false
        }
        if f.hdr != false, shades[key] == nil {
            let plain = await ExternalShade.look(master, s.opened.http, f.access, at: position)
            if let plain { shades[key] = plain }
            guard plain == true, !Task.isCancelled else {
                Perf.log("external: the smaller stream keeps the original's colour tags, not used")
                // 刚才看的时候它已经转起来了
                if let c = s.client { Task { await c.quit(master) } }
                return false
            }
        }
        guard !Task.isCancelled, sessions.contains(where: { $0 === s }) else { return false }
        granted = (path, cap, master, Date())
        return true
    }

    private static func shade(_ id: String, _ f: ExternalStream) -> String { id + "|" + (f.range ?? "") }

    /// 这一份要请服务器压到多少；放得动的、压不了的是 nil。朋友分享来的走的是云端，不在这儿管。
    /// looked：HDR 的要看过它压出来颜色对才算
    private func cap(_ path: String, _ f: ExternalStream, looked: Bool = true) -> Int? {
        guard ExternalEase.isOn, f.convert != nil, let slow, !weak.contains(slow.server), ExternalPath.server(of: path) == slow.server, let server = ExternalStore.shared.server(slow.server), server.kind.isMediaServer,
              server.base == slow.base, ExternalStore.shared.trips.net == slow.net, Date().timeIntervalSince(slow.at) < 1200, !ExternalShare.shared.isBorrowed(path),
              !looked || f.hdr == false || shades[Self.shade(slow.server, f)] == true, let need = f.need else { return nil }
        return ExternalEase.cap(need: need, pace: slow.pace)
    }

    /// 压小的那一份放着，网已经够放原画了：手上这一部不动，下一部照原画开
    private func noticeSpeed(_ s: Session) {
        guard slow != nil, s.opened.stream.cap != nil, let need = s.opened.stream.whole, let pace = (s.reel as? ExternalRelay)?.pace, ExternalEase.isBack(need: need, pace: pace) else { return }
        slow = nil
        Perf.log("external: fast enough again (\(Int(pace / 1000)) KB/s), the next one plays as it is")
    }

    // MARK: 换音轨（服务器转码的）

    private func listen(_ relay: ExternalRelay, _ path: String) {
        relay.onSound { i in Task { @MainActor in ExternalPlayback.shared.onSound?(path, i) } }
    }

    /// 重新要一份带第 sound 条声音的，从 position 接上：打开同一部时拿到的就是它。
    /// 服务器给不了的，菜单里去掉那一条，还放原来的。没有在转码的这一部是 false
    func choose(_ path: String, sound: Int, at position: Double) async -> Bool {
        guard let old = sessions.filter({ $0.path == path && $0.converted }).max(by: { $0.used < $1.used }),
              let relay = old.reel as? ExternalRelay, let client = old.client else { return false }
        let mine = round
        // 播放器跳过去时常常落在前面一个关键帧上：早几秒转起
        guard let master = try? await client.converted(old.opened.stream, sound: sound, at: max(0, position - 5)) else {
            relay.drop(sound: sound)
            // 记着的话，每次开播都要先换过去、再退回来
            TrackMemory.shared.audio(nil)
            return true
        }
        guard mine == round, sessions.contains(where: { $0 === old }) else { return false }
        var opened = old.opened
        opened.stream.transcode = master
        let token = PrecacheServer.newToken()
        let next = ExternalRelay(http: opened.http, master: master, headers: opened.stream.access, token: token, single: AVPlayer.eligibleForHDRPlayback,
                                 duration: opened.stream.duration, chapters: relay.marks, sounds: relay.voices, sound: sound, texts: relay.lend(), glossed: relay.gloss)
        listen(next, path)
        let s = Session(key: old.key, path: path, token: token, reel: next, entry: old.entry, isHLS: true, video: nil, converted: true, opened: opened)
        (s.position, s.paused, s.length, s.began, s.client) = (position, old.paused, old.length, old.began, client)
        (s.sound, s.text) = (sound, old.text)
        // 先让服务器停下前一份，再要新的；进度也接在它后面报
        end(old)
        s.sending = old.sending
        PrecacheServer.shared.mount(next, token: token)
        sessions.append(s)
        return true
    }

    /// 首选音轨（账户页）对得上、又不是服务器挑的那条。「原声」要问过才知道，不在这儿管
    private static func preferred(_ list: [ExternalStreamSound], now: Int?) -> Int? {
        // 这部剧、这部片上次亲手选的在前
        if list.count > 1, let now, let t = TrackMemory.shared.current?.audio,
           let i = t.best(list.map { TrackLabel(tag: $0.lang ?? "", name: $0.name ?? "", audio: true) }) { return list[i].index == now ? nil : list[i].index }
        let want = TrackPrefs.audio
        guard list.count > 1, let now, want != .auto, want != .natural, !want.matches(list.first { $0.index == now }?.lang ?? "") else { return nil }
        return list.first { s in
            let n = (s.name ?? "").lowercased()
            return want.matches(s.lang ?? "") && !n.contains("comment") && !n.contains("评论") && !n.contains("解说")
        }?.index
    }

    // MARK: 章节

    /// 开播以后才问到的章节（4.7、4.8、Jellyfin）。写进主列表：播放器下次读它时（重新连接、换音轨、再打开）就有。
    /// path 不写就是正在放的那一部
    func setChapters(_ list: [ExternalChapter], for path: String? = nil) {
        guard let s = path == nil ? reporting ?? sessions.max(by: { $0.used < $1.used }) : sessions.filter({ $0.path == path }).max(by: { $0.used < $1.used }) else { return }
        s.opened.stream.chapters = list
        if let r = s.reel as? ExternalRelay { r.setChapters(list) }
        if let r = s.reel as? ExternalReel { Task { await r.setChapters(list) } }
    }

    // MARK: 在放哪条音轨、字幕

    private func tracks(_ s: Session) -> ExternalTracks? {
        guard s.client != nil, !s.opened.stream.tracks.isEmpty else { return nil }
        return (s.reel as? ExternalReel)?.tracks(s.opened.stream.tracks) ?? (s.reel as? ExternalRelay)?.tracks(s.opened.stream.tracks)
    }

    /// 在那台服务器的别的客户端里选过的，在这份的菜单里是哪几条
    func remembered(_ path: String) -> TrackPrefs.Keep? {
        guard let s = sessions.filter({ $0.path == path }).max(by: { $0.used < $1.used }), let p = s.opened.stream.picked, let t = tracks(s) else { return nil }
        var k = TrackPrefs.Keep()
        k.audible = p.audio.flatMap { t.entry($0, audio: true) }
        k.legible = p.subtitle.flatMap { t.entry($0, audio: false) }
        k.legibleOff = p.subtitle == -1
        // 刚开头那几秒的进度也带上：不写的话，服务器记着的就没了
        if s.sound == nil, s.text == nil { (s.sound, s.text) = (k.audible == nil ? nil : p.audio, k.legible == nil && !k.legibleOff ? nil : p.subtitle) }
        return k
    }

    /// 播放器说在放哪两条：跟着进度报上去。人换过的，下一次进度马上报
    func tracks(_ path: String, audio: TrackWatch.Reading, subtitle: TrackWatch.Reading) {
        guard let s = sessions.filter({ $0.path == path }).max(by: { $0.used < $1.used }), let t = tracks(s) else { return }
        var sound = t.onlySound, text: Int?
        if case .one(let tag, let name) = audio { sound = t.index(audio: true, tag: tag, name: name) }
        switch subtitle {
        case .none: text = -1
        case .one(let tag, let name): text = t.index(audio: false, tag: tag, name: name)
        case .unknown: break
        }
        guard sound != s.sound || text != s.text else { return }
        (s.sound, s.text, s.reported) = (sound, text, .distantPast)
    }

    // MARK: 收拾

    /// 播放器关了。刚放着的那一部留两分钟：关了马上又点开的，不用再从头打开一遍
    func closed() {
        round += 1
        follow(nil)
        for j in opening.values { j.cancel() }
        opening = [:]
        early?.job.cancel()
        early = nil
        let last = reporting ?? sessions.filter { $0.unseen == nil }.max { $0.used < $1.used }
        for s in sessions where s !== last { end(s) }
        guard let s = last else { return }
        guard !s.converted, !s.ended, s.opened.stream.url?.isFileURL == false, let reel = s.reel as? ExternalReel, reel.keeps else { return end(s) }
        if reporting === s { stop(s) }
        s.used = Date()
        let stamp = s.used
        Task {
            await reel.rest()
            try? await Task.sleep(for: .seconds(120))
            if s.used == stamp, self.reporting !== s, self.sessions.contains(where: { $0 === s }) { self.end(s) }
        }
    }

    /// 换了账户、移除了服务器：先打开着的、关了还留着的都收掉。正在放的由播放器自己收
    func forget(_ server: String? = nil) {
        early?.job.cancel()
        early = nil
        for s in sessions where s !== reporting && (server == nil || ExternalPath.server(of: s.path) == server) { end(s) }
    }

    private func end(_ s: Session) {
        sessions.removeAll { $0 === s }
        if followed === s { follow(nil) }
        PrecacheServer.shared.unmount(token: s.token)
        // 转码的那一份还没放起来就关了，也要告诉服务器别转了
        if reporting === s { stop(s) } else if s.converted, !s.told { send(.stopped, s) }
        Task { await s.reel.close() }
    }

    // MARK: 进度报给那台服务器

    /// 放到哪儿了（播放器记进度时顺手告诉这里）：Emby / Jellyfin 的别的客户端能接着看。只报给用户自己的那台服务器。
    /// 换到别的影片时，前一部报「停了」。length：播放器读到的片长
    func progress(_ path: String, position: Double, paused: Bool, length: Double? = nil) {
        let s = sessions.filter { $0.path == path }.max { $0.used < $1.used }
        if let r = reporting, r !== s { stop(r) }
        // 真的放起来了才开始。换片时前一部停下来还会报一次，不能又给它接着收
        follow(paused && s !== followed ? nil : s)
        // 预告片、花絮不报：不然服务器上会多出「在看」的一条
        if ExternalMore.shared.isExtra(path) { return }
        guard let s, position.isFinite, position >= 0 else { return }
        s.used = Date()
        noticeSpeed(s)
        if let end = s.over {
            if position >= end - 2 { return }
            s.over = nil
        }
        // 跳到别处了：马上报，遥控着它的、别的设备上看着的才对得上
        let leapt = abs(position - s.position) > 15
        s.position = position
        if let length, length.isFinite, length > 0 { s.length = length }
        if reporting !== s {
            reporting = s
            s.told = false
            (s.paused, s.reported, s.began) = (paused, Date(), Date())
            send(.started, s)
        // 前面的还没发完（服务器连不上、答得慢）：隔十秒报一次的先不报，不越积越多
        } else if paused != s.paused || leapt && s.unsent < 2 || (Date().timeIntervalSince(s.reported) >= 10 && s.unsent == 0) {
            s.calls = s.calls || paused && !s.paused
            (s.paused, s.reported) = (paused, Date())
            send(.progress, s)
        }
        keepAlive(s)
    }

    /// 放到头了
    func finished(_ path: String, position: Double) {
        if followed?.path == path { follow(nil) }
        guard let s = reporting, s.path == path else { return }
        // 放完那一刻，手上记着的可能还是几秒前的：从那儿往后都算放完了
        s.over = s.position
        if position.isFinite, position > 0 { s.position = position }
        stop(s)
    }

    private func stop(_ s: Session) {
        if reporting === s { reporting = nil }
        pinging?.cancel()
        pinging = nil
        (s.told, s.calls) = (true, true)
        send(.stopped, s)
    }

    private func send(_ event: EmbyClient.PlaybackEvent, _ s: Session) {
        guard s.client != nil else { return }
        let before = s.sending, stream = s.opened.stream, path = s.path, at = s.position, paused = s.paused, length = s.length, began = s.began, sound = s.sound, text = s.text
        s.unsent += 1
        s.sending = Task {
            await before?.value
            defer { s.unsent -= 1 }
            guard let client = s.client else { return }
            var wrong = await client.report(event, stream: stream, position: at, paused: paused, length: length, audio: sound, subtitle: text)
            // 令牌作废了：照取清单那样用存着的密码登录一次，再报一遍
            if wrong == .signIn, let id = ExternalPath.server(of: path), let server = ExternalStore.shared.servers.first(where: { $0.id == id }) {
                do {
                    s.client = try await ExternalStore.shared.media(server) { c in
                        if let e = await c.report(event, stream: stream, position: at, paused: paused, length: length, audio: sound, subtitle: text) { throw e }
                        return c
                    }
                    wrong = nil
                } catch { wrong = error as? ExternalError ?? .unreachable }
            }
            if case .ended? = wrong, let why = wrong { s.ended = true; onEnded?(path, why); return }
            if wrong == nil, s.calls, let id = ExternalPath.server(of: path) {
                s.calls = false
                CloudNudge.shared.tell(state: id)
            }
            // 还是没报上去的先记着。刚开头的不记：补上去会冲掉服务器上原来的位置
            if wrong != nil, at >= 1, let item = stream.entry ?? stream.item {
                ExternalStore.shared.owe(path, item: item, position: at, length: length ?? stream.duration, began: began)
            }
        }
    }

    private func keepAlive(_ s: Session) {
        guard s.converted, s.paused else {
            pinging?.cancel()
            pinging = nil
            return
        }
        guard pinging == nil else { return }
        pinging = Task { [weak self, weak s] in
            // 停了一个小时的不管了：再放时服务器从那儿重新转
            for _ in 0..<120 {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard !Task.isCancelled, let self, let s, self.reporting === s else { return }
                self.send(.progress, s)
            }
        }
    }

    // MARK: 认格式

    /// .strm 指到的那份列表，这边连不连得上、是不是列表
    private nonisolated static func isPlaylist(_ u: URL, _ o: ExternalStore.Opened) async -> Bool {
        var r = URLRequest(url: u)
        for (k, v) in o.stream.headers { r.setValue(v, forHTTPHeaderField: k) }
        r.timeoutInterval = 15
        guard let body = try? await o.http.open(r) else { return false }
        defer { body.cancel() }
        guard body.response.statusCode == 200, let d = try? await body.next() else { return false }
        return String(decoding: d.prefix(64), as: UTF8.self).contains("#EXTM3U")
    }

    private nonisolated static func read(_ path: String, _ o: ExternalStore.Opened, _ online: ExternalOnline?, _ gloss: Task<ExternalGloss.Setup?, Never>) async throws -> ExternalFilm {
        // 放过的 MKV：索引在本机，服务器说的大小也没变，不再为了知道多大、是什么去读一遍文件头
        let known = o.stream.size.flatMap { ExternalIndexCache.known(path, size: $0, modified: o.file.modified) }
        return try await ExternalFilm.open(path, o.stream, files: o.stream.item == nil, http: o.http, transcoding: RemuxAudio.isAvailable, online: online, gloss: gloss, known: known,
                                           heads: ExternalIndexCache.heads(path, modified: o.file.modified),
                                           changed: { ExternalIndexCache.forget(path, size: $0, modified: o.file.modified) }) { file in
            try await ExternalIndexCache.disc(path, file, modified: o.file.modified, lasting: o.stream.duration)
        } index: { file in
            try await ExternalIndexCache.index(path, file, modified: o.file.modified)
        } decodes: { av1, dolbyOnly in
            // AV1 只有带硬解的机型放得了；杜比视界 5 档没有别的机型能看的底子，照普通 HEVC 放颜色全是错的
            if av1, !VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1) { throw ExternalError.unsupported("av1") }
            if dolbyOnly, !VTIsHardwareDecodeSupported(kCMVideoCodecType_DolbyVisionHEVC) { throw ExternalError.unsupported("dolby vision 5") }
        }
    }
}

/// 在线字幕上次问到的：有哪几条、文件的指纹（算它要读一次文件尾）。再放同一份时先用着，不等；后台照样再问一次，下次用新的
@MainActor
enum ExternalNotes {
    struct Note: Codable, Sendable {
        var hash: String?
        var lines: [ExternalOnline.Line] = []
        var at: Double
    }

    private static let file = "external-subs.json", most = 200
    private static var all: [String: Note]?

    private static func load() -> [String: Note] {
        if let all { return all }
        let l: [String: Note] = DiskCache.load([String: Note].self, file) ?? [:]
        all = l
        return l
    }

    static func recall(_ path: String, _ o: ExternalStore.Opened, _ online: ExternalOnline) {
        guard let size = o.stream.size, size > 0 else { return }
        let key = ExternalPath.hash("\(path)|\(size)|subs"), now = Date().timeIntervalSince1970
        if let n = load()[key], now - n.at < 14 * 86400 { online.recall(hash: n.hash, lines: n.lines) }
        online.heard = { hash, lines in
            Task { @MainActor in
                var l = load()
                l[key] = Note(hash: hash ?? l[key]?.hash, lines: lines ?? l[key]?.lines ?? [], at: Date().timeIntervalSince1970)
                if l.count > most { for k in l.sorted(by: { $0.value.at < $1.value.at }).prefix(l.count - most).map(\.key) { l[k] = nil } }
                all = l
                DiskCache.save(l, file)
            }
        }
    }
}

/// 建好的索引存在本机（只有轨道和分段在文件的哪儿，没有片名、地址）：接着看、再打开时不用重读文件头和文件尾
private enum ExternalIndexCache {
    private static let limit = 40

    private static var folder: URL { DiskCache.dir.appendingPathComponent("external-index", isDirectory: true) }

    /// 光盘镜像里的正片在哪儿：网盘上认一次要问好几趟
    static func disc(_ path: String, _ file: ExternalFileReader, modified: String?, lasting seconds: Double?) async throws -> ExternalDisc {
        let at = folder.appendingPathComponent(ExternalPath.hash("\(path)|\(file.size)|\(modified ?? "")|disc") + ".json")
        if let d = try? Data(contentsOf: at), let x = try? JSONDecoder().decode(ExternalDisc.self, from: d), x.version == ExternalDisc.current, x.size == file.size {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: at.path)
            return x
        }
        let x = try await ExternalDisc.open(file, lasting: seconds)
        Task.detached(priority: .utility) { save(x, at) }
        return x
    }

    private static func place(_ path: String, _ size: Int64, _ modified: String?) -> URL {
        folder.appendingPathComponent(ExternalPath.hash("\(path)|\(size)|\(modified ?? "")") + ".json")
    }

    static func index(_ path: String, _ file: ExternalFileReader, modified: String?) async throws -> RemuxIndex {
        if let x = known(path, size: file.size, modified: modified) { return x }
        let x = try await RemuxIndex.build(from: file)
        save(x, place(path, file.size, modified))
        return x
    }

    /// 以前建好的。没有、文件换过的是 nil
    static func known(_ path: String, size: Int64, modified: String?) -> RemuxIndex? {
        let at = place(path, size, modified)
        guard let d = try? Data(contentsOf: at), let x = try? JSONDecoder().decode(RemuxIndex.self, from: d), x.version == RemuxIndex.current, x.size == size else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: at.path)
        return x
    }

    /// 真去读时发现文件换过了，服务器还没扫到
    static func forget(_ path: String, size: Int64, modified: String?) {
        let at = place(path, size, modified)
        for u in [at, header(at)] { try? FileManager.default.removeItem(at: u) }
    }

    private static func header(_ at: URL) -> URL { at.deletingPathExtension().appendingPathExtension("head") }

    /// MP4 的文件头（RemuxHead）：一份几 MB，只留最近的十二部，太大的不存
    static func heads(_ path: String, modified: String?) -> RemuxHeads {
        RemuxHeads { size in
            let at = header(place(path, size, modified))
            guard let d = try? Data(contentsOf: at), let x = try? PropertyListDecoder().decode(RemuxHead.self, from: d), x.size == size else { return nil }
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: at.path)
            return x
        } save: { x in
            guard x.bytes <= 8 << 20 else { return }
            Task.detached(priority: .utility) {
                let e = PropertyListEncoder()
                e.outputFormat = .binary
                if let d = try? e.encode(x) { write(d, header(place(path, x.size, modified)), most: 12) }
            }
        }
    }

    private static func save<T: Encodable>(_ x: T, _ at: URL) {
        if let d = try? JSONEncoder().encode(x) { write(d, at, most: limit) }
    }

    /// 同一种的只留最近用过的 most 份
    private static func write(_ d: Data, _ at: URL, most: Int) {
        let fm = FileManager.default
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try? d.write(to: at, options: .atomic)
        guard let all = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]).filter({ $0.pathExtension == at.pathExtension }), all.count > most else { return }
        func date(_ u: URL) -> Date { (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast }
        for u in all.sorted(by: { date($0) > date($1) }).dropFirst(most) { try? fm.removeItem(at: u) }
    }
}
