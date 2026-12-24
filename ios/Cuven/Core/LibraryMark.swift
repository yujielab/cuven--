import Foundation

// MARK: - 片库的影片：标为已看、标为未看
//
// 自己 Emby、Jellyfin 上的记在那台服务器上（ExternalStore.mark）；片库的没有服务器记这个，记在观看进度里：
// 看完的电影没有进度，看完的一集留一条看到头的（PlaybackStore.watched）。标成已看的，自己服务器上的同一部、同一集也标（ExternalStore.seen）。

enum LibraryMark {
    /// 改哪几条。all：这一季的分集，先后排好；pick：第几个（nil 是一整季）；have：记着的；entry：还没有记录的，新的一条怎么写。
    /// 标完以后「接着放哪一集」和看完、没看时一样：
    /// · 标已看：正看到后面去了的，还是那一集；不然排上后面头一集没看过的
    /// · 标未看：正看到后面去了的，还是那一集；不然退回前面看完的那一集的下一集
    static func change(_ all: [EpisodeFile], _ pick: Int?, watched on: Bool, have: [String: WatchEntry], now: Date,
                       entry: (EpisodeFile) -> WatchEntry) -> (put: [WatchEntry], drop: [String]) {
        func at(_ n: Int) -> Date { now.addingTimeInterval(Double(n) * 0.001) }
        func full(_ f: EpisodeFile, _ t: Date) -> WatchEntry {
            var e = entry(f)
            let length = have[f.path].flatMap { $0.duration > 0 ? $0.duration : nil } ?? f.runtime.map { Double($0) * 60 } ?? 1
            (e.position, e.duration, e.updated) = (length, length, t)
            return e
        }
        /// 排着的：以前看过一截的从那儿接着
        func waiting(_ f: EpisodeFile, _ t: Date) -> WatchEntry {
            var e = entry(f)
            if let old = have[f.path], old.fraction < 0.9 { (e.position, e.duration) = (old.position, old.duration) } else { (e.position, e.duration) = (0, 0) }
            if e.duration <= 0 { e.queued = true }
            e.updated = t
            return e
        }
        /// 最近看的是第几个。排着、还没放过的不算
        func latest(but skip: Int) -> Int? {
            all.indices.filter { i in i != skip && have[all[i].path].map { $0.duration > 0 } == true }.max { (have[all[$0].path]!.updated, $0) < (have[all[$1].path]!.updated, $1) }
        }
        guard let pick, all.indices.contains(pick) else {
            return on ? (all.enumerated().map { full($1, at($0)) }, []) : ([], all.map(\.path).filter { have[$0] != nil })
        }
        let file = all[pick], last = latest(but: pick), idle = all.map(\.path).filter { p in p != file.path && have[p].map { $0.duration <= 0 } == true }
        if on {
            var put = [full(file, at(0))]
            if let last, last > pick {
                // 刚标的这一条时间最新，会把「接着放」拉回来：正看着的那一集往后挪一点
                var e = have[all[last].path]!
                e.updated = at(1)
                if e.hidden == true { e.hiddenAt = CloudClock.ms(e.updated) }
                put.append(e)
                // 它看完了、后面排着下一集的，那一集也跟着往后挪：不然最新的成了看完的这一集，整部剧从「继续观看」里没了
                if var n = all[(last + 1)...].compactMap({ have[$0.path] }).first(where: { $0.duration <= 0 }) {
                    n.updated = at(2)
                    if n.hidden == true { n.hiddenAt = CloudClock.ms(n.updated) }
                    put.append(n)
                }
                return (put, [])
            }
            let next = all[(pick + 1)...].first { (have[$0.path]?.fraction ?? 0) < 0.9 }
            if let next { put.append(waiting(next, at(1))) }
            return (put, idle.filter { $0 != next?.path })
        }
        var drop = idle + (have[file.path] == nil ? [] : [file.path])
        guard let last, last < pick, have[all[last].path]!.fraction >= 0.9 else { return ([], last.map { $0 > pick } == true ? drop.filter { $0 == file.path } : drop) }
        // 前面看完了的：它的下一集（多半就是刚标成未看的这一集）
        guard let next = all[(last + 1)...].first(where: { $0.path == file.path || (have[$0.path]?.fraction ?? 0) < 0.9 }) else { return ([], drop) }
        drop.removeAll { $0 == next.path }
        var e = waiting(next, at(0))
        if next.path == file.path { (e.position, e.duration, e.queued) = (0, 0, true) }
        return ([e], drop)
    }
}

extension AppModel {
    /// 片库的（不在用户自己的服务器上，也不是「文件」、WebDAV 里的）
    func inLibrary(_ path: String) -> Bool { !ExternalPath.isExternal(path) }

    /// 一集、一季标不标得了：片库的，或者媒体服务器上认得出是哪个条目的
    func canMark(_ path: String) -> Bool { inLibrary(path) || ExternalStore.shared.canMark(path) }

    /// 一部片库的电影能标什么。电影看完就没有记录，也没有「已看」的角标：看到一半的、自己服务器上有同一部还没标的才列，不然点了什么都不变
    func marks(film path: String) -> (watched: Bool, unwatched: Bool) {
        guard inLibrary(path) else { return (false, false) }
        let half = playback.resumePosition(path) != nil
        return (half || ExternalStore.shared.hasUnseenCopy(film: path), half)
    }

    func mark(film path: String, watched on: Bool) {
        playback.finish(path)
        // 标成没看过的，「没看过」里要找得到它：清掉的那一笔不算看完
        if on { ExternalStore.shared.seen(path) } else { LibraryMemory.shared.clear([path], playback.removed) }
    }

    /// 一季里有没有记录：有才列「标为未看」
    func hasMarks(season path: String) -> Bool { playback.entries.values.contains { $0.seriesPath == path } }

    /// 片库的一集（f）、一整季（f 是 nil）
    func mark(_ f: EpisodeFile?, of s: Series, in files: [EpisodeFile], watched on: Bool) {
        let all = files.sorted { ($0.ep ?? .max) < ($1.ep ?? .max) }, pick = f.flatMap { f in all.firstIndex { $0.path == f.path } }
        if f != nil, pick == nil { return }
        let title = storedTitle(path: s.path, seriesPath: s.path, fallback: s.name), art = playback.lastEpisode(of: s.path)?.artwork ?? seriesMetas[s.path]?.backdrop
        let have = Dictionary(playback.entries.values.filter { $0.seriesPath == s.path }.map { ($0.path, $0) }) { a, _ in a }
        var (put, drop) = LibraryMark.change(all, pick, watched: on, have: have, now: Date()) { f in
            var e = have[f.path] ?? WatchEntry(path: f.path, name: f.name, title: title, subtitle: f.text, artwork: art, position: 0, duration: 0, updated: Date(), seriesPath: s.path, episode: f.ep)
            (e.queued, e.hidden, e.hiddenAt) = (nil, nil, nil)
            return e
        }
        // 一整季标成未看：换过文件、已经不在这一季里的也清掉
        if f == nil, !on { drop = Array(have.keys) }
        playback.settle(put, dropping: drop)
        guard on else { return }
        if let f { ExternalStore.shared.seen(f.path, series: s.path, episode: f.label == nil ? f.ep : nil) } else { ExternalStore.shared.seen(season: s.path) }
    }

    /// 卡片的长按菜单里标一整季：手上没有分集，标已看时先去取。回成没成
    func mark(season s: Series, watched on: Bool) async -> Bool {
        guard on else { mark(nil, of: s, in: [], watched: false); return true }
        // 要整季的：没有网时别的地方拿下载好的那几集顶着，这里只标那几集就错了
        guard let files = try? await APIClient.shared.ownEpisodes(s.path), !files.isEmpty else { return false }
        mark(nil, of: s, in: files, watched: true)
        return true
    }
}
