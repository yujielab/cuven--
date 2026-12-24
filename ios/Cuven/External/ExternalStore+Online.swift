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

    /// 要放的这一份。下载了的没记文件名，清单里还有的用清单里的（只在本机看是蓝光还是网络版）
    func online(_ path: String, _ o: Opened) -> ExternalOnline {
        let name = o.file.name.isEmpty ? guests[path].flatMap(\.movie)?.files.first?.name ?? listed(path)?.name ?? "" : o.file.name
        // 自己拍的、音乐视频：没有字幕可找，什么都不发
        if isClip(path) { return ExternalOnline(.init(), name: "", duration: nil) { _, _, _, _ in (404, Data()) } }
        return ExternalOnline(work(path), name: name, duration: o.stream.duration) { await APIClient.shared.onlineSubs($0, $1, $2, $3) }
    }

    // MARK: 没有中文字幕的综艺（ExternalGloss）

    static let glossFolder = "external-gloss"

    /// 要不要翻：是综艺的才有。有没有中文字幕，打开了文件才知道（ExternalGloss.pick）。
    /// 说不准是不是综艺的、节目本来就说中文的、中文字幕压在画面上的、不愿意把数据交给 Cuven 的是 nil
    func gloss(_ path: String, _ o: Opened) async -> ExternalGloss.Setup? {
        guard let uid = user, !DemoData.enabled, !isClip(path), !ExternalMore.shared.isExtra(path), !ExternalCloud.shared.isDeclined,
              let (id, key) = ExternalPath.split(path), let (series, _) = episode(path, id, key), let t = ExternalPath.tv(series),
              !ExternalGloss.saysChinese(o.file.name.isEmpty ? listed(path)?.name ?? "" : o.file.name) else { return nil }
        let show = catalog(id)?.show(t.show), online = NetworkAuto.shared.currentPath?.online != false
        let tmdb = ExternalShelf.known(show?.tmdb) ?? ExternalShelf.known(model?.season(path: series)?.tmdbId ?? model?.seriesMetas[series]?.id)
        var meta = model?.seriesMetas[series]
        // 从「继续观看」直接放的，资料可能还没取过：问一声，等不了多久
        if meta?.genreNames == nil, online, let tmdb {
            let job = Task { try? await APIClient.shared.tmdb(query: "", year: nil, type: "tv", id: tmdb, full: false) }
            if let m = await ExternalOnline.value(of: job, within: 2) { meta = m ?? meta }
        }
        guard ExternalGloss.isVariety((show?.genres ?? []) + (meta?.genreNames ?? [])) else { return nil }
        // TMDB 把粤语记成 cn
        let spoken = meta?.originalLanguage.map { $0 == "cn" ? "yue" : $0 }
        if let spoken, ExternalGloss.isChinese(spoken) { return nil }
        let name = "\(path)|\(o.stream.size ?? 0)|", up = online ? await GlossPulse.up(uid) : false
        return ExternalGloss.Setup(show: .init(tmdb: tmdb, spoken: spoken), ask: { body, seconds in
            let r = await ExternalCloudAPI.reach(Backend.captionsBase, uid, "POST", "/v1/captions", body, seconds: seconds)
            return r.0 == 0 ? nil : (r.0, r.1)
        }, early: [.auto, .simplified, .traditional, .bilingual].contains(TrackPrefs.subtitle), online: up) {
            GlossKeep.open(ExternalPath.hash(name + $0), in: DiskCache.dir.appendingPathComponent(Self.glossFolder, isDirectory: true))
        }
    }

    /// 上次看到哪儿：先打开着的那一份，从这儿往后先翻着
    func startPoint(_ path: String) -> Double { model?.playback.resumePosition(path) ?? 0 }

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

    static func up(_ user: String) async -> Bool {
        if let s = seen, Date().timeIntervalSince(s.at) < (s.up ? 600 : 60) { return s.up }
        let up = await ExternalCloudAPI.reach(Backend.captionsBase, user, "GET", "/v1/health", nil, seconds: 3).0 == 200
        seen = (up, Date())
        return up
    }
}
