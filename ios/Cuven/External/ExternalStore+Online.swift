import Foundation

/// 在线字幕按什么去找（ExternalOnline）：是哪一部、第几季第几集。只发编号
extension ExternalStore {
    private func work(_ path: String) -> ExternalOnline.Work {
        guard let (id, key) = ExternalPath.split(path) else { return .init() }
        let c = catalogs[id], item = String(key.prefix { $0 != "~" })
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
        for t in catalogs[id]?.shows ?? [] {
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

    func isClip(_ path: String) -> Bool {
        guard let (id, key) = ExternalPath.split(path) else { return false }
        let item = String(key.prefix { $0 != "~" })
        return (catalogs[id]?.movie(item) ?? guests[ExternalPath.file(id, item)]?.movie).map { $0.clip == true } ?? (model?.metas[path]?.isClip == true)
    }

    private func listed(_ path: String) -> ExternalFile? {
        guard let (id, key) = ExternalPath.split(path) else { return nil }
        return catalogs[id]?.movie(String(key.prefix { $0 != "~" }))?.files.first { $0.key == key }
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
