import Foundation

/// 换设备时从 Cuven Max Cloud 拿回来的几台（ExternalCloud）怎么摆出来、怎么登录；云端说登录不认了、被拦了的，这台设备自己看一眼
extension ExternalStore {
    /// 行先摆出来，还没登录。同一台已经在名单里的不动
    func place(_ s: ExternalServer, secret: ExternalSecret) {
        guard let user, server(s.id) == nil else { return }
        ExternalVault.save(secret, user, s.id)
        servers.append(s)
        status[s.id] = .syncing
        save()
    }

    /// 别的设备改过的收进来：名字、挑过的库、有哪几条线路。正用着的是哪条、登录的那一份是这台自己的。
    /// 线路要真的存下来：只记成「对齐了」，下一轮又拿这台旧的去盖别人刚改的，两台都开着就来回盖
    func take(_ s: ExternalServer) {
        guard let i = servers.firstIndex(where: { $0.id == s.id }) else { return }
        let old = servers[i].lines
        servers[i].lines = s.lines
        update(s)
        if old != s.lines { save() }
    }

    /// 摆出来的这台登录：别处也正要用它的话，等的是同一次。登录好了是 nil；密码不对的已经记下来等人重新输，不反复试
    func enter(_ id: String) async -> ExternalError? {
        guard let s = server(id) else { return .cancelled }
        do {
            try await media(s) { _ in }
            return server(id) == nil ? .cancelled : nil
        } catch {
            let e = Self.plain(error)
            if server(id) != nil, status[id] == .syncing { status[id] = e == .cancelled ? .idle : .failed(e) }
            return e
        }
    }

    /// 登录好了：读一遍，看到哪儿也拿来
    func entered(_ id: String) {
        guard let s = server(id) else { return }
        switched(s)
        refresh(id)
        pullStates(least: 0, only: id)
        ExternalShare.shared.signedInAgain(id)
    }

    /// 问一句认不认这台设备的登录。不认了的，拿存着的密码重新登录一次（media 里只试一次，不行就记下来等人）。
    /// 好好的是 nil；没有密码可用的，名单里写要重新登录
    func look(_ id: String) async -> ExternalError? {
        await waitReady()
        guard let s = server(id) else { return .cancelled }
        guard !needsHand(id) else { return .signIn }
        do {
            guard s.kind.isMediaServer else {
                try await WebDAVClient(base: s.base, transport: client(s).transport).check()
                return nil
            }
            try await media(s) { _ = try await $0.me() }
            return nil
        } catch {
            let e = Self.plain(error)
            if e == .signIn, server(id) != nil, (secret(id).password ?? "").isEmpty { status[id] = .failed(e) }
            // 只是样子像的服务器没有这个接口：应了，没有不认
            return e == .notFound || e == .badResponse ? nil : e
        }
    }
}
