import Foundation

/// 「文件」里的文件夹（ExternalFolder）：选取、重新选取，和放的时候要等系统先下完的
extension ExternalStore {
    /// 这个文件夹的出口。书签旧了换来的新的存回钥匙串
    func disk(_ s: ExternalServer) -> FolderDisk {
        let id = s.id, uid = user
        return FolderDisk(secret(id).bookmark) { [weak self] old, new in
            Task { @MainActor in
                // 这会儿里换了人、移除了、重新选取过
                guard let self, let uid, self.user == uid, self.server(id) != nil else { return }
                var k = self.secret(id)
                guard k.bookmark == old else { return }
                k.bookmark = new
                ExternalVault.save(k, uid, id)
            }
        }
    }

    /// 系统的选取器给的那个文件夹，还没收进来。id：给加过的哪一个重新选取：编号、名字、看到哪儿了都照旧
    func picked(_ url: URL, for id: String? = nil) async throws -> ExternalConnect.Draft {
        let old = server(id), known = old == nil ? servers.filter { $0.kind == .folder } : []
        let marks = known.compactMap { s in secret(s.id).bookmark.map { (server: s, bookmark: $0) } }
        let d = try await ExternalConnect.folder(url, known: marks, device: Self.device)
        guard let old else { return d }
        d.close()
        let http = ExternalHTTP(base: old.base, login: nil, trusted: nil)
        http.disk = FolderDisk(d.secret.bookmark)
        return ExternalConnect.Draft(server: old, secret: d.secret, http: http, device: Self.device)
    }

    func isInFolder(_ path: String) -> Bool { server(ExternalPath.server(of: path))?.kind == .folder }

    /// 没有网也放得了：下载好的、接着的硬盘和文件夹里的
    func playsOffline(_ path: String) -> Bool {
        if Precache.shared.item(path: path)?.isWhole == true { return true }
        guard isInFolder(path), let id = ExternalPath.server(of: path) else { return false }
        if case .failed? = status[id] { return false }
        return true
    }

    /// 只有个名字、内容还在网上的（iCloud 云盘、别家的网盘）：请系统下到这台设备，下完了才往下走。人关了播放器就不等了，系统照样下。
    /// 先打开着的（ahead）不为它去下
    func arrive(_ o: Opened, _ path: String, ahead: Bool) async throws {
        guard let u = o.stream.url, let disk = o.http.disk else { return }
        guard try await !here(disk, u) else { return }
        guard !ahead else { throw ExternalError.cancelled }
        try await disk.fetch(u)
        // 旁边的字幕也一样，小得很，顺手
        for t in o.stream.subtitles where (try? await disk.isHere(t.url)) == false { try? await disk.fetch(t.url) }
        Perf.log("external: asking the system to download the file first")
        defer { ExternalPlayback.shared.onFetching?(path, false) }
        // 刚叫了去下的几秒里，系统说的可能还是上一次没下成；断网的先等一会儿，多半是换网那一下
        var turns = 0, offline = 0
        while try await !here(disk, u) {
            ExternalPlayback.shared.onFetching?(path, true)
            offline = NetworkAuto.shared.currentPath?.online == false ? offline + 1 : 0
            if offline > 8 { throw ExternalError.fetching }
            if turns > 4, try await disk.isFailed(u) { throw ExternalError.fetching }
            turns += 1
            do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { throw ExternalError.cancelled }
        }
    }

    /// 下完那一刻，系统拿真的换掉占位的：中间可能哪个都不在，再看一眼才算没了
    private func here(_ disk: FolderDisk, _ u: URL) async throws -> Bool {
        do { return try await disk.isHere(u) } catch ExternalError.notFound {
            do { try await Task.sleep(nanoseconds: 500_000_000) } catch { throw ExternalError.cancelled }
            do { return try await disk.isHere(u) } catch ExternalError.notFound { throw ExternalError.removed }
        }
    }
}
