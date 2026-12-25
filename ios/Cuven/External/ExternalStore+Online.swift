import Foundation

/// 在线字幕按什么去找（ExternalOnline）：是哪一部、第几季第几集。只发编号
extension ExternalStore {
    private func work(_ path: String) -> ExternalOnline.Work {
        guard let (id, key) = ExternalPath.split(path) else { return .init() }
        let c = catalog(id), item = String(key.prefix { $0 != "~" })
        if let (series, number) = episode(path, id, key), let t = ExternalPath.tv(series) {
            let show = c?.show(t.show)
            return .init(isMovie: false, tmdb: ExternalShelf.known(show?.tmdb) ?? ExternalShelf.known(model?.season(path: series)?.tmdbId ?? model?.seriesMetas[series]?.id),
                         imdb: Self.imdb(show?.imdb), season: t.season, episode: number)
        }
        let m = c?.movie(item) ?? guests[ExternalPath.file(id, item)]?.movie
        return .init(tmdb: ExternalShelf.known(m?.tmdb) ?? ExternalShelf.known(model.flatMap { a in a.video(path: path).flatMap { a.meta($0)?.id } }), imdb: Self.imdb(m?.imdb))
    }

    /// 一集：在哪一季里、第几集。刚点开过的那几季里找；从「继续观看」直接放的，记着是哪一季
    private func episode(_ path: String, _ id: String, _ key: String) -> (series: String, number: Int?)? {
        if let hit = opened(episode: key, on: id) { return hit }
        // 副标题不是「第 n 集」的，是没写集号的那种
        if let e = model?.playback.entries[path], let s = e.seriesPath, let n = e.episode { return (s, e.subtitle?.hasPrefix("第 \(n)") == false ? nil : n) }
        for t in catalog(id)?.shows ?? [] {
            for s in t.seasons { if let e = s.episodes.first(where: { $0.file.key == key }) { return (ExternalPath.season(id, t.key, s.number), e.number) } }
        }
        return nil
    }

    private static func imdb(_ s: String?) -> String? {
        guard let s, s.range(of: #"^(tt)?\d{5,10}$"#, options: .regularExpression) != nil else { return nil }
        return s
    }

    /// 自己拍的：手机、相机起的文件名。只有一个时间、一串编号的，要清单里也没有片名才算（「沙丘 (2021)/<编号>.mkv」照样找字幕）
    private func isOurs(_ path: String, _ name: String) -> Bool {
        guard let auto = ExternalNaming.auto(name, ExternalNaming.read(name).specs) else { return false }
        guard auto != .camera, let (id, key) = ExternalPath.split(path), let c = catalog(id) else { return auto == .camera }
        if let m = c.movie(key) { return m.bare == true }
        return c.shows.first { $0.seasons.contains { $0.episodes.contains { $0.file.key == key } } }?.bare == true
    }

    /// 要放的这一份。下载了的没记文件名，清单里还有的用清单里的（只在本机看是蓝光还是网络版）
    func online(_ path: String, _ o: Opened) -> ExternalOnline {
        let name = o.file.name.isEmpty ? guests[path].flatMap(\.movie)?.files.first?.name ?? listed(path)?.name ?? "" : o.file.name
        // 自己拍的（手机、相机起的文件名）、音乐视频：没有字幕可找，什么都不发。下载在本机的那一份没记着地址，从清单里看
        let href = o.file.href ?? ExternalPath.split(path).flatMap { webdavFile($0.0, $0.1)?.href }
        let raw = href.map { (($0.removingPercentEncoding ?? $0) as NSString).lastPathComponent }
        if isClip(path) || raw.map({ isOurs(path, $0) }) == true { return ExternalOnline(.init(), name: "", duration: nil) { _, _, _, _ in (404, Data()) } }
        return ExternalOnline(work(path), name: name, duration: o.stream.duration) { await APIClient.shared.onlineSubs($0, $1, $2, $3) }
    }

    // MARK: 没有中文字幕的综艺（ExternalGloss）

    static let glossFolder = "external-gloss"

    /// 要不要翻：是综艺的才有。片子里、旁边有没有中文字幕，打开了文件才知道（ExternalGloss.pick）。
    /// 说不准是不是综艺的、节目本来就说中文的、服务器说有中文字幕的、中文压在画面上的是 nil；没同意接 Cuven Max Cloud 的也是（只有 Plex、文件夹的人没被问过）。
    /// name：点播放时的文件名，下载在本机的那一份自己不记名字
    func gloss(_ path: String, _ o: Opened, name: String) async -> ExternalGloss.Setup? {
        guard let uid = user, !DemoData.enabled, ExternalCloud.shared.agreed, !isClip(path), !ExternalMore.shared.isExtra(path),
              let (id, key) = ExternalPath.split(path), let (series, _) = episode(path, id, key), let t = ExternalPath.tv(series),
              !o.stream.tracks.contains(where: { !$0.isAudio && ExternalGloss.isChinese($0.lang ?? "") }),
              ![name, o.file.name, listed(id, key)?.name ?? "", (o.file.href ?? listed(id, key)?.href)?.removingPercentEncoding ?? ""].contains(where: ExternalGloss.saysChinese) else { return nil }
        let show = catalog(id)?.show(t.show), online = NetworkAuto.shared.currentPath?.online != false
        let tmdb = ExternalShelf.known(show?.tmdb) ?? ExternalShelf.known(model?.season(path: series)?.tmdbId ?? model?.seriesMetas[series]?.id)
        var meta = model?.seriesMetas[series]
        // 从「继续观看」直接放的，资料可能还没取过；服务器只写了类型的，还不知道说什么话
        let known = !(show?.genres ?? []).isEmpty || meta?.genreNames != nil
        if meta?.originalLanguage == nil, !known || ExternalGloss.isVariety((show?.genres ?? []) + (meta?.genreNames ?? [])), online, let tmdb {
            let job = Task { try? await APIClient.shared.tmdb(query: "", year: nil, type: "tv", id: tmdb, full: false) }
            if let m = await ExternalOnline.value(of: job, within: 2) { meta = m ?? meta }
        }
        guard ExternalGloss.isVariety((show?.genres ?? []) + (meta?.genreNames ?? [])) else { return nil }
        // TMDB 把粤语记成 cn
        let spoken = meta?.originalLanguage.map { $0 == "cn" ? "yue" : $0 }
        if let spoken, ExternalGloss.isChinese(spoken) { return nil }
        // 这部剧里亲手关了字幕、选了别的语言的（TrackMemory 排在首选项前面）：等人选了再翻
        let picked = TrackMemory.shared.current, early = picked?.off != true && picked?.subtitle.map { ExternalGloss.isChinese($0.lang) } != false
            && (picked?.subtitle != nil || [.auto, .simplified, .traditional, .bilingual].contains(TrackPrefs.subtitle))
        let mark = "\(path)|\(o.stream.size ?? 0)|", up = online ? await GlossPulse.up(uid) : false
        // 一条字幕都没有时手机自己听：听不懂这种话的没有
        var ear: ExternalGloss.Ear?
        #if canImport(Speech) && os(iOS)
        let net = NetworkAuto.shared.currentPath
        if let spoken { ear = await GlossEars.offer(spoken, metered: net?.metered != false || net?.constrained != false) }
        #endif
        var out = ExternalGloss.Setup(show: .init(tmdb: tmdb, spoken: spoken), ask: { body, seconds in
            // 放到一半关掉了 Cuven Max Cloud：从这一句起就不再发
            guard await ExternalCloud.shared.agreed else { return nil }
            let r = await ExternalCloudAPI.reach(Backend.captionsBase, uid, "POST", "/v1/captions", body, seconds: seconds)
            return r.0 == 0 ? nil : (r.0, r.1)
        }, early: early, online: up) {
            GlossKeep.open(ExternalPath.hash(mark + $0), in: DiskCache.dir.appendingPathComponent(Self.glossFolder, isDirectory: true))
        }
        out.ear = ear
        return out
    }

    func isClip(_ path: String) -> Bool {
        guard let (id, key) = ExternalPath.split(path) else { return false }
        let item = String(key.prefix { $0 != "~" })
        return (catalog(id)?.movie(item) ?? guests[ExternalPath.file(id, item)]?.movie).map { $0.clip == true } ?? (model?.metas[path]?.isClip == true)
    }

    private func listed(_ path: String) -> ExternalFile? {
        guard let (id, key) = ExternalPath.split(path) else { return nil }
        return catalog(id)?.movie(String(key.prefix { $0 != "~" }))?.files.first { $0.key == key }
    }

    /// 详情页：还没打开文件，只有编号。片长不报：服务器列表里写的和放的时候说的常常差一点，那边会当成两份去查
    func online(_ path: String) -> ExternalOnline? {
        let w = work(path)
        return w.tmdb == nil && w.imdb == nil ? nil : ExternalOnline(w, name: "", duration: nil) { await APIClient.shared.onlineSubs($0, $1, $2, $3) }
    }

    /// 下载完了：找来的中文字幕也存一份。没找到的下次再问（放的时候也会问）
    func keepOnline(_ path: String) async {
        guard !DemoData.enabled, let dir = Precache.shared.folder(of: path), ExternalCopy.Found.load(in: dir) == nil,
              let o = await kept(path), let url = o.stream.url, let file = try? await ExternalFileReader.open(http: o.http, url: url, headers: [:]) else { return }
        let ask = online(path, o)
        guard let main = await ask.lines(file, within: 30).first(where: \.isMain) else { return }
        let x = o.stream.container == "mkv" ? try? await RemuxIndex.build(from: file) : nil
        guard let text = await ask.text(main, fps: x?.video.fps, times: x.flatMap(ExternalOnline.times)), !text.isEmpty, Precache.shared.folder(of: path) == dir else { return }
        ExternalCopy.Found(lang: main.lang, label: main.label).save(text, in: dir)
    }
}

/// 字幕服务在不在：不在的话那一条不列出来，菜单和原来一样。问到了管十分钟，没问到的过一分钟再问
@MainActor
private enum GlossPulse {
    private static var seen: (up: Bool, at: Date)?
    private static var asking: Task<Bool, Never>?

    /// 连同换令牌最多等 3 秒。几处一起问的只问一次；问的那头不要了也接着问完，下次就知道
    static func up(_ user: String) async -> Bool {
        if let s = seen, Date().timeIntervalSince(s.at) < (s.up ? 600 : 60) { return s.up }
        let job = asking ?? Task {
            let up = await ExternalCloudAPI.reach(Backend.captionsBase, user, "GET", "/v1/health", nil, seconds: 5).0 == 200
            (seen, asking) = ((up, Date()), nil)
            return up
        }
        asking = job
        return await ExternalOnline.value(of: job, within: 3) ?? false
    }
}
