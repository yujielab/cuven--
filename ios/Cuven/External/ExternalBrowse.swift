import Foundation
import Observation

/// 媒体服务器（Emby / Jellyfin）按需取的那一半（用户要求 2026-12-23「不要扫库应该用高效的办法对这种大型emby库」、
/// 「emby和其他库智能处理合并到影片库和改进聚合搜索」）：
/// · 清单里只有最新的一小批和用过的（ExternalKept），一轮几个小请求；
/// · 点开一部：取全它的资料，再问问每台服务器有没有同一部，有的并进来当别的版本、别的季；
/// · 翻一个库、搜索：拿到的一页换成卡片（host），资料只交给 AppModel 画卡用，不进片库
extension ExternalStore {
    /// 每台记着最新加入的电影、最近更新的剧各这么多部
    static let newest = 40
    /// 刚问过的不再问
    private static let fresh: Double = 600

    func server(_ id: String?) -> ExternalServer? { id.flatMap { id in servers.first { $0.id == id } } }

    /// 能去问的媒体服务器：口令不对、证书没人认的等人来改，不一遍遍试
    var reachable: [ExternalServer] {
        servers.filter { $0.kind.isMediaServer && !needsHand($0.id) && !ExternalCloud.shared.isEntering($0.id) }
    }

    // MARK: 清单

    /// 在看、想看、下载了的是哪几部
    func pins(_ id: String) -> Set<String> {
        guard let model else { return [] }
        var all: [(path: String, series: String?)] = model.playback.entries.values.map { ($0.path, $0.seriesPath) }
        all += model.watchlist.items.map { ($0.key, nil) }
        all += Precache.shared.items.values.map { ($0.path, $0.series) }
        return ExternalCatalog.pins(id, all)
    }

    /// 读一轮。这会儿里点开过别的：并的时候用手上最新的那份清单
    func latest(_ given: ExternalServer) async throws -> ExternalCatalog {
        let now = Date().timeIntervalSince1970, have = catalogs[given.id] ?? ExternalCatalog(), pins = pins(given.id), limit = Self.newest
        var s = given
        // 用过一阵的：先弄清楚它认不认按编号问，再去核对用过的那几部
        if s.loose == nil, s.kind == .emby, let one = have.movies.first?.key ?? have.shows.first?.key { await sound(s, one); s.loose = server(s.id)?.loose }
        let (news, roots) = try await media(s) { c in
            let r = try await c.rooms(s.roots)
            return (try await c.news(have, pins: pins, roots: r.all, fresh: r.fresh, limit: limit, now: now), r.all)
        }
        rooms[s.id] = roots
        if s.loose == nil, s.kind == .emby, let one = news.movies.first?.key ?? news.shows.first?.key { await sound(s, one) }
        // 藏起来的、没挑的：存着的那几排不要了（空的 = 整台，这一轮没问有哪几个库）
        if !roots.isEmpty {
            await ExternalPages.shared.open(s.id)
            ExternalPages.shared.keep(libraries: roots, s.id)
        }
        var c = catalogs[s.id] ?? ExternalCatalog()
        c.take(news, pins: self.pins(s.id), now: now)
        return c
    }

    /// 是不是真的认按编号、按条件问：加进来以后拿刚列出来的一部试一次，记着
    private func sound(_ s: ExternalServer, _ item: String) async {
        guard let honest = try? await media(s, { try await $0.honors(item) }), let i = servers.firstIndex(where: { $0.id == s.id && $0.base == s.base }) else { return }
        servers[i].loose = !honest
        save()
    }

    /// 要去哪几个库里找（空的 = 整台）
    func room(_ s: ExternalServer) async throws -> [ExternalRoot] {
        if let r = rooms[s.id] { return r }
        let r = try await media(s) { try await $0.resolve(s.roots) }
        rooms[s.id] = r
        return r
    }

    /// 这台服务器的页面上列哪几个库
    func libraries(_ id: String) async throws -> [ExternalRoot] {
        await waitReady()
        guard let s = server(id) else { throw ExternalError.notFound }
        pullStates(least: 10, only: id)
        do {
            let l = try await media(s) { s.roots.isEmpty ? try await $0.libraries() : try await $0.resolve(s.roots) }
            await ExternalPages.shared.open(id)
            ExternalPages.shared.keep(libraries: l, id)
            return l
        } catch { throw Self.plain(error) }
    }

    /// 上次列着哪几个：一点进来先画它，再去问。要人重新登录的没有
    func shelved(_ id: String) async -> [ExternalRoot]? {
        await waitReady()
        guard let s = server(id), !needsHand(id) else { return nil }
        await ExternalPages.shared.open(id)
        return ExternalPages.shared.libraries(s)
    }

    private func put(_ list: [ExternalTitle], _ id: String) async {
        // 一季都没有的剧是空壳（同一部剧在服务器的几个库里各有一个条目，集只在其中一个里）：清单里本来没有的不收
        let list = list.filter { t in t.show.map { !$0.seasons.isEmpty || catalogs[id]?.show($0.key) != nil } ?? true }
        guard !list.isEmpty, server(id) != nil else { return }
        let now = Date().timeIntervalSince1970, old = catalogs[id]
        for t in list { catalogs[id, default: ExternalCatalog()].put(t, now: now) }
        guard let c = catalogs[id], c != old else { return }
        changed(id)
        await shelve()
        ask()
    }

    // MARK: 点开

    /// 点开了一部电影：取全（几个版本、简介、演员）。取不到就用手上有的
    func open(film path: String) async {
        await waitReady()
        guard ExternalPath.tv(path) == nil, let (id, key) = ExternalPath.split(path), let s = server(id), s.kind.isMediaServer else { return }
        let item = String(key.prefix { $0 != "~" }), have = catalogs[id]?.movie(item)
        if let have, have.brief != true, Date().timeIntervalSince1970 - (have.opened ?? 0) < Self.fresh { return }
        // 翻库、搜索时看到的：先按手上的收进来，页面上马上就是片库里的一部
        let slot = ExternalPath.file(id, item), card = guests[slot]
        if have == nil, let card { await put([card], id) }
        guard let got = try? await media(s, { try await $0.titles([item]) }) else { return }
        if let t = got.first {
            vacant[slot] = nil
            return await put([t], id)
        }
        vacant[slot] = ""
        // 列表上有、按编号却没有（榜单那样拼出来的库）：真的那一份在别的库里，找到了就不留这张空的
        guard let t = card ?? have.map({ .movie($0) }), let real = try? await everywhere(ExternalWanted(t), on: s).filter({ $0.key != t.key }) else { return }
        // 没找到的，刚才先收进来的那张也拿掉：放不了的不进片库
        guard have == nil || !real.isEmpty else { return }
        catalogs[id]?.movies.removeAll { $0.key == t.key }
        guard let one = real.first(where: { $0.movie?.files.isEmpty == false }) else { changed(id); return await shelve() }
        await put(real, id)
        vacant[slot] = ExternalPath.file(id, one.key)
    }

    /// 列表上有、按编号问却说没有的那一条：同一台上真有的那一份在哪儿
    func real(of path: String) -> String? { vacant[String(path.prefix { $0 != "~" })].flatMap { $0.isEmpty ? nil : $0 } }

    /// 整台服务器上找这一部，不管用户挑了哪几个库：人点开的就是它
    private func everywhere(_ w: ExternalWanted, on s: ExternalServer) async throws -> [ExternalTitle] {
        // 先按编号，再按名字（真的那一份可能没写编号；没有年份的对不上，不搜）
        for asked in [w.tmdb == nil ? nil : w, w.year == nil || w.names.isEmpty ? nil : ExternalWanted(isMovie: w.isMovie, names: w.names, year: w.year)].compactMap({ $0 }) {
            let l = try await media(s) { c in try await c.filled(try await c.matching([asked], in: [], full: true)) }.filter { w.isSame($0) && $0.show?.seasons.isEmpty != true }
            if !l.isEmpty { return l }
        }
        return []
    }

    /// 点开了一部剧：有哪几季
    func open(show path: String) async throws {
        await waitReady()
        guard let t = ExternalPath.tv(path) else { throw ExternalError.notFound }
        guard let s = server(t.server) else {
            // 朋友分享来的：有的就是清单里那几季
            if catalog(t.server)?.show(t.show) != nil { return }
            throw ExternalError.notFound
        }
        guard s.kind.isMediaServer else { return }
        let have = catalogs[s.id]?.show(t.show), known = have?.seasons.isEmpty == false, card = guests[ExternalPath.show(s.id, t.show)]?.show ?? have
        if let have, known, Date().timeIntervalSince1970 - (have.opened ?? 0) < Self.fresh { return }
        do {
            guard let one = try await media(s, { try await $0.show(t.show, card: card) }) else { throw ExternalError.notFound }
            await put([.show(one)], s.id)
        } catch {
            if !known { throw Self.plain(error) }          // 上次问到过的先用着
        }
    }

    /// 加入想看、开始放、下载了：收进清单，下次打开还在
    func adopt(_ path: String) {
        guard ready, model != nil, !DemoData.enabled, let s = server(ExternalPath.server(of: path)), s.kind.isMediaServer else { return }
        Task { if ExternalPath.tv(path) != nil { try? await open(show: path) } else { await open(film: path) } }
    }

    /// 点了一条链接（小组件、通知、分享来的），片库里没有这一部（AppModel.retryPendingLink）：存着的清单先读进来。
    /// 知道是哪一部的只问那一台；只有编号的每台问一句，没有的再等正在读的那几台读完
    func seek(_ path: String?, film tmdb: Int?) async {
        await waitReady()
        if let path, server(ExternalPath.server(of: path))?.kind.isMediaServer == true {
            if ExternalPath.tv(path) != nil { try? await open(show: path) } else { await open(film: path) }
            return
        }
        if let tmdb { await look(for: ExternalWanted(isMovie: true, tmdb: tmdb, names: [])) }
        await waitRead()
    }

    /// 每台服务器上有没有这一部：有的并进来，电影多几个版本，剧多几季。慢的、连不上的不耽误别的。同一部正在问的等同一次。
    /// byName：按片名找，服务器上没写编号的那几个条目也算
    func look(for w: ExternalWanted, byName: Bool = false) async {
        guard !DemoData.enabled, w.tmdb != nil || !w.names.isEmpty else { return }
        await waitReady()
        guard ready, model != nil else { return }
        var ask = w
        if byName { ask.tmdb = nil }
        if let job = looking[ask] { return await job.value }
        if let at = looked[ask], Date().timeIntervalSince(at) < Self.fresh { return }
        looked[ask] = Date()
        unlooked[ask] = nil
        let job = Task { [ask] in
            await withTaskGroup(of: Void.self) { g in
                for s in self.reachable {
                    g.addTask {
                        do {
                            let l = try await self.matching([ask], on: s, full: true)
                            await self.put(l.filter { w.isSame($0) }, s.id)
                        } catch { await self.forget(ask, Self.plain(error)) }
                    }
                }
            }
        }
        looking[ask] = job
        await job.value
        if looking[ask] == job { looking[ask] = nil }
    }

    /// 清单里这部剧有哪几季：点开的这个条目的，和同一部剧别的条目、别的服务器上的
    func seasons(known path: String, _ w: ExternalWanted) -> [Series] {
        guard let model else { return [] }
        let same = catalogs.flatMap { id, c in c.shows.filter { !$0.seasons.isEmpty && w.isSame(.show($0)) }.map { ExternalPath.show(id, $0.key) } }
        let keys = Set(([path] + same).compactMap { model.season(ofShow: $0).map { model.showKey($0) } })
        return keys.isEmpty ? [] : model.series.filter { !$0.isWhole && keys.contains(model.showKey($0)) }
    }

    /// 点开了一部还不知道有哪几季的剧。点开的条目可能是空壳（用户真机 2026-12-23「没有可播放的剧集」：同一部剧在服务器的两个库里各有一个条目，
    /// 集只在其中一个里）：去别的条目、别的服务器上找。哪儿都没有的是空的，没问成的抛出原因
    func seasons(opening path: String, _ w: ExternalWanted) async throws -> [Series] {
        var problem: Error?
        do { try await open(show: path) } catch { problem = error }
        for byName in [false, true] {
            let all = seasons(known: path, w)
            guard all.isEmpty, !Task.isCancelled else { return all }
            // 按名字找要对得上年份，没有年份的不用找
            if byName, w.tmdb == nil || w.year == nil { continue }
            await look(for: w, byName: byName)
        }
        var all = seasons(known: path, w)
        // 挑过库、藏过库的，上面只在那几个库里找；榜单那样拼出来的库，问它要哪一部都只回它自己那几条。再在整台上找一次
        if all.isEmpty, let s = server(ExternalPath.server(of: path)), s.kind.isMediaServer, rooms[s.id]?.isEmpty != true, !Task.isCancelled {
            do {
                await put(try await everywhere(w, on: s), s.id)
                all = seasons(known: path, w)
            } catch { unlooked[w] = Self.plain(error) }
        }
        // 说「没有」之前：有哪一步没问成的，说那一步的错
        if all.isEmpty, let problem {
            var asks = [w, w]
            asks[1].tmdb = nil
            throw Self.plain(problem) == .notFound ? asks.lazy.compactMap { self.unlooked[$0] }.first ?? problem : problem
        }
        return all
    }

    /// 没问成：下次点开再问
    private func forget(_ w: ExternalWanted, _ why: ExternalError) {
        looked[w] = nil
        if why != .cancelled { unlooked[w] = why }
    }

    func matching(_ w: [ExternalWanted], on s: ExternalServer, full: Bool) async throws -> [ExternalTitle] {
        let roots = try await room(s)
        return try await media(s) { c in
            let l = try await c.matching(w, in: roots, full: full)
            return full ? try await c.filled(l) : l
        }
    }

    // MARK: 翻库、搜索

    /// 按名字找；只写了一个年份的，再加上那一年的
    func search(_ q: TitleText.Query, on s: ExternalServer) async throws -> [ExternalTitle] {
        let roots = try await room(s)
        return try await media(s) { c in
            async let named = c.search(q.text, in: roots)
            guard let y = q.year, q.whole == String(y), roots.isEmpty || roots.contains(where: { $0.holds(movies: true) || $0.holds(movies: false) }) else { return try await named }
            async let dated = c.page(in: roots.count == 1 ? roots[0] : nil, years: [y], genres: [], movies: true, shows: true, at: 0, limit: 30).titles
            var seen = Set<String>()
            return (try await named + (try await dated)).filter { seen.insert($0.slot).inserted }
        }
    }

    func host(_ id: String, _ titles: [ExternalTitle]) async -> [HomeEntry] { await cards(id, titles).map(\.entry) }

    /// 拿到的一页换成卡片，先后不变。清单里已经有的用清单里的那一份（几个版本、进度都对得上）。
    /// kept：存在本机的（ExternalPages），马上就画：资料不等，字标等露出来再问（showing）
    func cards(_ id: String, _ titles: [ExternalTitle], kept: Bool = false) async -> [(title: ExternalTitle, entry: HomeEntry)] {
        if !kept {
            join(id, titles)
            await facts(titles)
        }
        guard let s = server(id), let model else { return [] }
        let mine = catalogs[id] ?? ExternalCatalog()
        var more = ExternalCatalog(), slots: [(title: ExternalTitle, slot: String)] = []
        for t in titles {
            switch t {
            case .movie(let m):
                let have = mine.movie(m.key)
                slots.append((t, ExternalPath.file(id, have?.key ?? m.key)))
                if have == nil { more.movies.append(m) }
            case .show(let x):
                slots.append((t, ExternalPath.show(id, x.key)))
                if mine.show(x.key) == nil { more.shows.append(x) }
            }
        }
        for m in more.movies { guests[ExternalPath.file(id, m.key)] = .movie(m) }
        for t in more.shows { guests[ExternalPath.show(id, t.key)] = .show(t) }
        // 清单里没有它们，不记下来的话，每次收拾册子（prune）都把刚问到的封面和字标扔掉
        book.note((more.movies.map { .movie($0) } + more.shows.map { .show($0) }).flatMap { (t: ExternalTitle) -> [String] in
            let k: ExternalBook.Kind = t.isMovie ? .movie : .tv
            return (ExternalShelf.known(t.tmdb) == nil && !t.isClip ? [ExternalBook.key(k, t.title, t.year)] : []) + (number(t).map { [ExternalBook.key(k, $0)] } ?? [])
        }, now: Date().timeIntervalSince1970)
        let shelf = ExternalShelf.build([(server: s, catalog: more)], book: book, english: ContentLanguage.current != nil)
        model.host(shelf)
        model.spotlightSaw(shelf.videos, on: s)
        if !kept { dress(more) }
        let films = Dictionary(shelf.videos.map { ($0.path, $0) }) { a, _ in a }, shows = Dictionary(shelf.series.map { ($0.path, $0) }) { a, _ in a }
        var seen = Set<String>()
        return slots.compactMap { p -> (title: ExternalTitle, entry: HomeEntry)? in
            guard seen.insert(p.slot).inserted else { return nil }
            let e: HomeEntry? = p.title.isMovie ? (films[p.slot] ?? model.video(path: p.slot)).map { .movie($0) }
                : (shows[p.slot] ?? model.season(ofShow: p.slot)).map { .series($0) }
            return e.map { (p.title, $0) }
        }
    }

    /// 片名、海报和片库里别的一样用 TMDB 的（只发编号）。最多等一秒多：等不到就用服务器自己的，不先出一张又换一张。
    /// 服务器没写编号的（用户 2026-12-23「如果emby不提供改用Cuven Max Cloud提供」「仅补封面和海报logo」）：同意过 Cuven Max Cloud 的，
    /// 拿片名和年份去认是哪一部，只用它的画面和字标（ExternalShelf.art），片名、简介还是服务器自己的
    private func facts(_ titles: [ExternalTitle]) async {
        let lang = ContentLanguage.current, now = Date().timeIntervalSince1970
        let want = titles.compactMap { t in ExternalShelf.known(t.tmdb).map { (kind: t.isMovie ? ExternalBook.Kind.movie : .tv, id: $0) } }
            .filter { book.wants($0.kind, $0.id, english: lang != nil, now: now) }
        let bare = !ExternalCloud.shared.agreed ? [] : titles.filter { t in
            ExternalShelf.known(t.tmdb) == nil && !t.isClip && t.year != nil && book.wantsName(t.isMovie ? .movie : .tv, t.title, t.year, now: now)
        }
        guard !want.isEmpty || !bare.isEmpty else { return }
        // 两样一起问：按片名认的慢，不让有编号的等它。等不及先出了卡的，认出来以后自己换
        let named = Task { await recognize(bare, lang, now) }
        let job = Task<Void, Error> {
            await learn(want)
            await named.value
        }
        _ = try? await Self.first(job, within: 1.2)
    }

    /// 这几个编号的片名、海报（一次 80 部）：册子里已经有的不问。回问成了没有
    @discardableResult
    func learn(_ ids: [(kind: ExternalBook.Kind, id: Int)]) async -> Bool {
        let lang = ContentLanguage.current, now = Date().timeIntervalSince1970, uid = user
        for chunk in Self.chunks(ids.filter { book.wants($0.kind, $0.id, english: lang != nil, now: now) }, 80) {
            guard let got = try? await APIClient.shared.metaByID(chunk.map { (type: $0.kind.rawValue, id: $0.id) }, logo: false, lang: lang), got.byId, uid == user else { return false }
            for k in chunk {
                guard let answer = got.items[ExternalBook.key(k.kind, k.id)] else { continue }
                if let m = answer { book.put(m, k.kind, k.id) } else { book.miss(k.kind, k.id, now: now) }
            }
            // 还不在清单里：不记下来的话，收拾册子时又扔了
            book.note(chunk.map { ExternalBook.key($0.kind, $0.id) }, now: now)
        }
        return true
    }

    private func recognize(_ titles: [ExternalTitle], _ lang: String?, _ now: Double) async {
        let uid = user, asked = Dictionary(titles.map { (ExternalBook.query($0.isMovie ? .movie : .tv, $0.title, $0.year), $0) }) { a, _ in a }
        guard !asked.isEmpty, let got = try? await APIClient.shared.metaBatch(Array(asked.keys), lang: lang), uid == user else { return }
        var fresh = Set<String>()
        for (q, t) in asked {
            guard let answer = got[q] else { continue }              // 这次没问成
            let k = t.isMovie ? ExternalBook.Kind.movie : .tv, hit = answer.flatMap { m in (m.type == "tv") == (k == .tv) && (m.id ?? 0) > 0 ? m : nil }
            book.name(k, t.title, t.year, is: hit?.id, now: now)
            guard let hit, let id = hit.id else { continue }
            book.put(hit, k, id)
            book.note([ExternalBook.key(k, id)], now: now)
            fresh.insert(ExternalBook.key(k, id))
            queue(k, id, front: false)
        }
        renew(fresh)
        logos()
    }

    // MARK: 卡上的字标

    /// 用户真机 2026-12-23「没有logo 需要进详情页加载才有」：海报先出来，字标跟着在后台问，问到一批就加到卡上。
    /// 问过的记在册子里，下次直接有
    private func dress(_ c: ExternalCatalog) {
        for t in c.movies.map({ ExternalTitle.movie($0) }) + c.shows.map({ .show($0) }) {
            if let id = number(t) { queue(t.isMovie ? .movie : .tv, id, front: false) }
        }
        logos()
    }

    /// 服务器页上的一张卡露出来了（ServerViews）：还没有字标的排到最前面。一页几百部，照排进来的先后问，
    /// 人正看着的那几张要等一两分钟（用户真机 2026-12-23 第二次说「fix」）
    func showing(_ e: HomeEntry) {
        let path: String
        switch e {
        case .movie(let v): path = v.path
        case .series(let s): path = s.path
        }
        guard let (id, key) = ExternalPath.split(path) else { return }
        let show = ExternalPath.tv(path)?.show, kind: ExternalBook.Kind = show == nil ? .movie : .tv
        // 翻到的，和清单里的（最新的一小批、用过的）
        let own: ExternalTitle? = show.flatMap { catalogs[id]?.show($0).map { .show($0) } } ?? catalogs[id]?.movie(String(key.prefix { $0 != "~" })).map { .movie($0) }
        guard let t = own ?? guests[path], let tmdb = number(t), queue(kind, tmdb, front: true) else { return }
        if own != nil { logoShelf.insert(ExternalBook.key(kind, tmdb)) }
        logos()
    }

    /// TMDB 编号：服务器写的，没写的看认没认出来
    private func number(_ t: ExternalTitle) -> Int? { ExternalShelf.known(t.tmdb) ?? (t.isClip ? nil : book.id(t.isMovie ? .movie : .tv, t.title, t.year)) }

    /// 要问的才排：没有字标、没在问着、不是刚没问成的
    @discardableResult
    private func queue(_ k: ExternalBook.Kind, _ id: Int, front: Bool) -> Bool {
        let key = ExternalBook.key(k, id), now = Date()
        if let i = logoQueue.firstIndex(where: { $0.kind == k && $0.id == id }) {
            if front { logoQueue.append(logoQueue.remove(at: i)) }
            return front
        }
        guard book.wantsLogo(k, id, english: ContentLanguage.current != nil, now: now.timeIntervalSince1970), logoAsked[key].map({ $0 <= now }) ?? true else { return false }
        // 问着的这会儿里不再排
        logoAsked[key] = now.addingTimeInterval(60)
        logoQueue.append((k, id))
        return true
    }

    /// 一次十部，最多三批一起，排在后面的先问。一排卡片是一张张露出来的：等一下，凑成一批
    private func logos() {
        guard logoWait == nil else { return }
        logoWait = Task {
            try? await Task.sleep(nanoseconds: 120_000_000)
            logoWait = nil
            while logoJobs < 3, !logoQueue.isEmpty {
                let chunk = Array(logoQueue.suffix(10))
                logoQueue.removeLast(chunk.count)
                logoJobs += 1
                Task {
                    await logos(chunk)
                    logoJobs -= 1
                    // 一阵问完了：存下来，下次打开 App 直接有
                    if logoJobs == 0, logoQueue.isEmpty { saveBook() }
                    logos()
                }
            }
        }
    }

    /// 问一批。没问成的（后端忙、超时、TMDB 那边没答）过一会儿再问，一部最多四次：不然这一页上就一直没有
    private func logos(_ chunk: [(kind: ExternalBook.Kind, id: Int)]) async {
        let lang = ContentLanguage.current, uid = user
        let got = try? await APIClient.shared.metaByID(chunk.map { (type: $0.kind.rawValue, id: $0.id) }, logo: true, lang: lang)
        guard uid == user else { return }
        var fresh = Set<String>(), left: [(kind: ExternalBook.Kind, id: Int)] = []
        for k in chunk {
            let key = ExternalBook.key(k.kind, k.id)
            guard let got, got.byId, let answer = got.items[key] else { left.append(k); continue }
            if let m = answer { book.put(m, k.kind, k.id); fresh.insert(key) } else { book.miss(k.kind, k.id, now: Date().timeIntervalSince1970) }
        }
        renew(fresh)
        if !logoShelf.isDisjoint(with: fresh) {
            logoShelf.subtract(fresh)
            Task { await shelve() }
        }
        left = left.filter { k in
            let key = ExternalBook.key(k.kind, k.id), n = (logoTries[key] ?? 0) + 1
            logoTries[key] = n
            return n < 4
        }
        guard !left.isEmpty, let n = left.compactMap({ logoTries[ExternalBook.key($0.kind, $0.id)] }).max() else { return }
        Task {
            try? await Task.sleep(nanoseconds: UInt64([5.0, 20, 60][min(n, 3) - 1] * 1e9))
            guard uid == user else { return }
            for k in left {
                logoAsked[ExternalBook.key(k.kind, k.id)] = nil
                queue(k.kind, k.id, front: false)
            }
            logos()
        }
    }

    /// 这几部的资料换新的：翻到过的重算一遍卡上要的
    private func renew(_ keys: Set<String>) {
        guard !keys.isEmpty, let model else { return }
        var some: [String: ExternalCatalog] = [:]
        for (path, t) in guests {
            guard let id = number(t), keys.contains(ExternalBook.key(t.isMovie ? .movie : .tv, id)), let s = ExternalPath.server(of: path) else { continue }
            switch t {
            case .movie(let m): some[s, default: ExternalCatalog()].movies.append(m)
            case .show(let x): some[s, default: ExternalCatalog()].shows.append(x)
            }
        }
        let list = some.compactMap { id, c in server(id).map { (server: $0, catalog: c) } }
        if !list.isEmpty { model.host(ExternalShelf.build(list, book: book, english: ContentLanguage.current != nil)) }
    }
}

extension AppModel {
    /// 自己拍的、音乐视频
    func isClip(_ v: Video) -> Bool { v.isExternal && meta(v)?.isClip == true }
}

extension ExternalWanted {
    /// 服务器上的这一条
    init(_ t: ExternalTitle) {
        self.init(isMovie: t.isMovie, tmdb: ExternalShelf.known(t.tmdb), names: [t.title, t.original].compactMap { $0 }, year: t.year)
    }

    /// 片库里的这部剧
    @MainActor
    init(_ s: Series, _ model: AppModel) {
        let m = model.seriesMetas[s.path]
        self.init(isMovie: false, tmdb: ExternalShelf.known(model.tmdbID(s)), names: [s.title ?? m?.title, m?.originalTitle, s.en ?? m?.en].compactMap { $0 },
                  year: m?.year.flatMap { Int($0.prefix(4)) })
    }
}

// MARK: - 一页页往下翻

/// 媒体服务器上的一串：翻到哪儿取到哪儿。一个库一个（服务器的页面），或者每台一起（片库的年份页、类型页接着往下翻）。
/// 没筛过的「最新加入」先画上次看到的（ExternalPages），同时去问头一页：一样的不动，不一样的换掉，问不到的就用着
@MainActor
@Observable
final class ServerFeed {
    enum Scope: Hashable {
        case library(server: String, root: ExternalRoot?, sort: ExternalSort, filter: ExternalFilter = ExternalFilter(), reversed: Bool = false)
        /// 每台服务器上这几年的、这几种类型的（空的 = 不限）
        case everywhere(movies: Bool, shows: Bool, years: [Int], genres: [String])
    }

    private struct Source { var server: String, root: ExternalRoot?, at = 0, done = false }

    let scope: Scope
    /// 一次取几部
    private let size: Int
    private(set) var entries: [HomeEntry] = []
    /// 翻的是放合集的那个库：有哪几个合集
    private(set) var sets: [ExternalSet] = []
    private(set) var loading = false
    private(set) var failed: ExternalError?
    private(set) var done = false
    /// 取过几页（占位卡的编号跟着它：取回来的全被滤掉时，占位卡换了编号再出现一次，接着取）
    private(set) var turn = 0
    /// 画着的是上次看到的，服务器那边还没对过：下次露出来再问
    private(set) var isOld = false
    @ObservationIgnored private var sources: [Source]?
    @ObservationIgnored private var seen = Set<String>()
    /// 存着的那一串后面，自己接着翻来的
    @ObservationIgnored private var later: [(title: ExternalTitle, entry: HomeEntry)] = []
    /// 服务器自己的头一页来过了
    @ObservationIgnored private var checked = false

    init(_ s: Scope, size: Int = 60) { scope = s; self.size = size }

    private var store: ExternalStore { .shared }
    private var pages: ExternalPages { .shared }
    var isEmpty: Bool { entries.isEmpty && sets.isEmpty }

    /// 存着上次样子的那种：一个库、最新加入、什么都没筛
    private var place: (server: String, root: ExternalRoot)? {
        guard case .library(let id, let root?, .added, let filter, false) = scope, filter.isEmpty, ExternalPages.keeps(root) else { return nil }
        return (id, root)
    }
    /// 只要一排的不往下翻：存着的再多也只画这么几部
    private var most: Int { size < EmbyClient.pageSize ? size : .max }

    /// 还要不要取第一页：一部都没有，或者画着的是上次的
    var isWaiting: Bool { isEmpty || isOld }

    /// 接着取一页。正在取、取完了的不动
    func more() async {
        guard !loading, !done || isOld else { return }
        loading = true
        failed = nil
        defer { loading = false }
        if let place, !checked, isEmpty { await recall(place) }
        do {
            var list: [Source]
            if let sources { list = sources } else { list = try await start() }
            var got: [(title: ExternalTitle, entry: HomeEntry)] = [], more: [ExternalSet] = [], wrong: ExternalError?
            for (i, r) in await turnAll(list) {
                switch r {
                case .success(let p):
                    got += await store.cards(list[i].server, p.titles)
                    more += p.sets
                    if let place { pages.take(p, at: list[i].at, place.server, place.root) }
                    list[i].at = p.next ?? list[i].at
                    list[i].done = p.next == nil
                case .failure(let e):
                    wrong = e
                    if list.count > 1 { list[i].done = true }          // 几台一起的：连不上的这回不要了，别的接着翻
                }
            }
            // 页面走了，这一页没取完：下次还从这儿取
            guard !Task.isCancelled else { return }
            if let place, !checked {
                // 问不到：画着的留着，不说。再露出来时再问
                if wrong != nil, !isEmpty { return rest() }
                if wrong == nil, let row = pages.row(place.server, place.root) {
                    (checked, isOld) = (true, false)
                    await draw(place)
                    if most == .max {
                        // 后面存着的都画上了：接着从那儿往下取。存着的这几天里服务器上拿掉过几部的，往回多取几部，出过的不再出
                        if row.count > got.count { list[0].at = max(list[0].at, (row.next ?? 0) - 20) }
                        list[0].done = row.next == nil
                    }
                    got = []
                }
            } else if place != nil { later += got }
            sources = list
            if case .everywhere = scope { got = got.sorted { Self.added($0.entry) > Self.added($1.entry) } }
            let new = got.filter { fresh($0.title, $0.entry) }.map(\.entry), groups = more.filter { seen.insert("set:" + $0.id).inserted }
            // 没有多出来的不写：写了界面就重算一遍
            if !new.isEmpty { entries += new }
            if !groups.isEmpty { sets += groups }
            turn += 1
            done = list.allSatisfy(\.done)
            if let wrong, list.count == 1 || isEmpty && done { failed = wrong; done = list.count > 1 }
        } catch {
            failed = ExternalStore.plain(error)
        }
    }

    /// 往下拉的：从头一页重问。来了再换，一样的不动；问不到的，手上的留着
    func renew() async {
        // 上一次的还没收完：等它，不然这一排就停在灰框上
        while loading, !Task.isCancelled { try? await Task.sleep(nanoseconds: 50_000_000) }
        guard !Task.isCancelled else { return }
        loading = true
        defer { loading = false }
        let now = ServerFeed(scope, size: size)
        for _ in 0..<3 where now.isEmpty && !now.done && now.failed == nil && !Task.isCancelled { await now.more() }
        guard !Task.isCancelled else { return }
        guard now.failed == nil, !now.isOld else {
            if isEmpty { failed = now.failed }
            return
        }
        (sources, seen, later, checked, isOld, failed, done) = (now.sources, now.seen, now.later, now.checked, false, nil, now.done)
        turn += 1
        if entries != now.entries { entries = now.entries }
        if sets != now.sets { sets = now.sets }
    }

    /// 上次看到的先画上。从云端拉来的只有编号，片名问到一批画一批
    private func recall(_ p: (server: String, root: ExternalRoot)) async {
        await pages.open(p.server)
        guard let row = pages.row(p.server, p.root) else { return }
        await draw(p)
        isOld = !isEmpty
        let lack = store.kept(row, on: p.server, most: most).lack
        guard !lack.isEmpty else { return }
        Task {
            for some in ExternalStore.chunks(lack, 80) {
                guard await store.learn(some) else { return }
                await draw(p)
                guard !checked, !isEmpty else { continue }
                isOld = true
                // 服务器那边已经说了连不上
                if failed != nil { rest() }
            }
        }
    }

    /// 画着上次的，这会儿问不到服务器：不再往下取
    private func rest() {
        (failed, done) = (nil, true)
    }

    /// 存着的那一串画成卡片，和手上的一样就不动
    private func draw(_ p: (server: String, root: ExternalRoot)) async {
        guard let row = pages.row(p.server, p.root) else { return }
        let now = await store.cards(p.server, store.kept(row, on: p.server, most: most).titles, kept: true)
        seen = []
        let all = (now + later).filter { fresh($0.title, $0.entry) }.map(\.entry)
        if all != entries { entries = all }
    }

    /// 出过卡的不再出。同一部放在两个文件夹里的，Emby 4.7、4.8 上是两个条目：编号一样的也算出过，点开时几份会并在一起
    private func fresh(_ t: ExternalTitle, _ e: HomeEntry) -> Bool {
        guard seen.insert(e.id).inserted else { return false }
        return ExternalShelf.known(t.tmdb).map { seen.insert("\(t.isMovie ? "movie" : "tv"):\($0)").inserted } ?? true
    }

    func retry() async {
        if isEmpty { sources = nil; done = false }
        failed = nil
        await more()
    }

    private func start() async throws -> [Source] {
        switch scope {
        case .library(let id, let root, _, _, _): return [Source(server: id, root: root)]
        case .everywhere(let movies, let shows, _, _):
            var out: [Source] = []
            for s in store.reachable {
                guard let roots = try? await store.room(s) else { continue }
                if roots.isEmpty { out.append(Source(server: s.id, root: nil)) }
                out += roots.filter { movies && $0.holds(movies: true) || shows && $0.holds(movies: false) }.map { Source(server: s.id, root: $0) }
            }
            return out
        }
    }

    private func turnAll(_ list: [Source]) async -> [(Int, Result<ExternalPage, ExternalError>)] {
        await withTaskGroup(of: (Int, Result<ExternalPage, ExternalError>).self) { g in
            for (i, s) in list.enumerated() where !s.done {
                g.addTask { (i, await self.page(s)) }
            }
            var out: [(Int, Result<ExternalPage, ExternalError>)] = []
            for await x in g { out.append(x) }
            return out.sorted { $0.0 < $1.0 }
        }
    }

    private func page(_ x: Source) async -> Result<ExternalPage, ExternalError> {
        guard let s = store.server(x.server) else { return .failure(.notFound) }
        let scope = scope, size = size
        do {
            return .success(try await store.media(s) { c in
                switch scope {
                case .library(_, let root, let sort, let filter, let reversed): return try await c.page(in: root, sort: sort, filter: filter, reversed: reversed, at: x.at, limit: size)
                case .everywhere(let movies, let shows, let years, let genres):
                    return try await c.page(in: x.root, years: years, genres: genres, movies: movies, shows: shows, at: x.at, limit: size)
                }
            })
        } catch { return .failure(ExternalStore.plain(error)) }
    }

    private static func added(_ e: HomeEntry) -> String {
        switch e {
        case .movie(let v): return v.addedKey
        case .series(let s): return s.added ?? ""
        }
    }
}

// MARK: - 筛选菜单里的类型

/// 每个库里有哪几种类型：第一次点开筛选菜单才问，记七天
@MainActor
@Observable
final class ServerGenres {
    static let shared = ServerGenres()

    private struct Kept: Codable { var at: Double, names: [String] }
    private static let file = "external-genres.json"

    private var lists: [String: Kept]
    /// 正在问的，和这回打开 App 没问成的
    @ObservationIgnored private var asked = Set<String>()

    private init() {
        let now = Date().timeIntervalSince1970
        lists = (DiskCache.load([String: Kept].self, Self.file) ?? [:]).filter { now - $0.value.at < 7 * 86_400 }
    }

    /// 同一台服务器，换个账户看得见的不一样
    private func key(_ server: String, _ root: ExternalRoot) -> String { "\(ExternalStore.shared.user ?? "")/\(server)/\(root.id)" }

    /// 菜单里的一行：显示的名字，和服务器上算在它里面的几种写法（Action、动作）。还没问到是 nil
    func groups(_ server: String, _ root: ExternalRoot) -> [(name: String, raw: [String])]? {
        guard let names = lists[key(server, root)]?.names else { return nil }
        var out: [(name: String, raw: [String])] = []
        for n in names {
            let shown = ExternalGenre.chinese([n])?.first ?? n
            if let i = out.firstIndex(where: { $0.name == shown }) { out[i].raw.append(n) } else { out.append((shown, [n])) }
        }
        return out
    }

    func load(_ server: String, _ root: ExternalRoot) {
        let k = key(server, root)
        guard lists[k] == nil, let s = ExternalStore.shared.server(server), asked.insert(k).inserted else { return }
        Task {
            guard let names = try? await ExternalStore.shared.media(s, { try await $0.genres(in: root) }) else { asked.remove(k); return }
            lists[k] = Kept(at: Date().timeIntervalSince1970, names: names)
            DiskCache.save(lists, Self.file)
        }
    }
}

/// 筛选菜单里的年份：近几年一年一行，再往前按年代（一年一行要列一百行）
enum ServerYears {
    static func recent(_ now: Int) -> [Int] { Array((now - 7...now).reversed()) }
    /// 从最早还没列全的那个年代往回，到 1950 年代
    static func decades(_ now: Int) -> [Int] { Array(stride(from: (now - 8) / 10 * 10, through: 1950, by: -10)) }
    static let earlier = Array(1900...1949)
}
