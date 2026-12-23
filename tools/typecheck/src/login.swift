// 登录、权限、换线路：App 自己的 ExternalStore 对着假的 Emby（tests/login.mjs）走一遍
import Foundation
import FoundationNetworking

@MainActor enum LoginCheck {
    static func run(_ env: [String: String]) async {
        let ctl = env["LOGIN"]!, a = env["LINE_A"]!, b = env["LINE_B"]!, c = env["LINE_C"]!, store = ExternalStore.shared
        for d in UserDefaults.standard.dictionaryRepresentation().keys where d.hasPrefix("cuven") { UserDefaults.standard.removeObject(forKey: d) }
        UserDefaults.standard.set("OLD-DEVICE", forKey: "cuven.external.device")
        /// 改假服务器的样子；回来的是上次以后来过什么（「A GET /emby/…」）
        func set(_ q: String) async -> [String] {
            let (d, _) = try! await URLSession.shared.data(from: URL(string: "\(ctl)/?\(q)")!)
            return (try? JSONDecoder().decode([String].self, from: d)) ?? []
        }
        func code<X>(_ body: () async throws -> X) async -> String { do { _ = try await body(); return "-" } catch { return (error as? ExternalError)?.code ?? "\(error)" } }
        func same<X: Equatable>(_ x: X, _ y: X, _ n: String) { T.ok(x == y, n, "得到 \(x)，应是 \(y)") }
        func settled(_ id: String) async { _ = await T.wait(20) { store.status[id] != .syncing }; try? await Task.sleep(nanoseconds: 50_000_000) }

        store.attach(AppModel(), user: "u1")
        let device = ExternalStore.device
        same(device.id, ExternalPath.hash("OLD-DEVICE|u1"), "设备编号搬进钥匙串：还是原来那个")
        T.ok(UserDefaults.standard.string(forKey: "cuven.external.device") == nil && Keychain.get(account: "cuven.external.device") != nil, "UserDefaults 里不留")

        guard let found = try? await ExternalConnect.find(.emby, address: a, device: device), let draft = try? await store.signIn(found, username: "me", password: "p", editing: nil) else { return T.ok(false, "连上") }
        store.add(draft.server, secret: draft.secret)
        let id = draft.server.id
        await settled(id)
        func now() -> ExternalServer { store.server(id)! }
        same(store.status[id], .idle, "清单取好了")
        same(now().policy?.plays, true, "权限")
        func poster() -> String { store.catalogs[id]?.movies.first?.images?.poster ?? "没有" }
        T.ok(poster().hasPrefix(a + "/emby/"), "海报的地址", poster())

        // ── 权限：刷新时跟上；不许放的不发请求 ──
        _ = await set("plays=0")
        store.refresh(id); await settled(id)
        same(now().policy?.plays, false, "管理员关了播放：刷新一次就知道")
        _ = await set("")
        same(await code { try await store.open(ExternalPath.file(id, "1"), name: "x.mkv") }, ExternalError.refused.code, "不许放")
        same(await set("plays=1"), [], "没发请求")
        store.refresh(id); await settled(id)
        same(now().policy?.plays, true, "又许了")

        // ── 清单回 403：不掉线、不当成要登录 ──
        _ = await set("list=403")
        store.refresh(id); await settled(id)
        same(store.status[id], .failed(.forbidden), "清单 403")
        same([store.reachable.map(\.id) == [id], store.needsHand(id)], [true, false], "还在能问的名单里")
        _ = await set("list=")
        store.refresh()
        same(await set(""), [], "刚回过 403：自动刷新先歇着")
        store.refresh(id); await settled(id)
        same(store.status[id], .idle, "点「更新」就好了")

        // ── 换线路 ──
        let two = ExternalLine(base: b + "/emby", name: "乙"), other = ExternalLine(base: c + "/emby", name: "别人的")
        store.add(line: other, to: id); store.add(line: two, to: id)
        same(now().routes.map(\.base), [a, c, b].map { $0 + "/emby" }, "三条线路")
        T.ok(await store.time(two, on: id) != nil, "测快慢")
        let wrong = await store.time(other, on: id)
        same(wrong, nil, "编号对不上的当连不上")
        for bad in ["401", "403", "404", "429"] {
            _ = await set("A=\(bad)")
            _ = await code { try await store.libraries(id) }
            T.ok(!(await set("A=")).contains { $0.hasPrefix("B") }, "\(bad) 不换线路")
            same(now().base, a + "/emby", "\(bad) 还是原来那条")
            store.add(now(), secret: ExternalSecret(password: "p", token: "t0")); await settled(id)
        }
        same(now().routes.map(\.name), [nil, "别人的", "乙"], "重新登录以后线路还在")
        _ = await set("A=502")
        async let x = code { try await store.libraries(id) }
        async let y = code { try await store.room(now()) }
        same(await [x, y], ["-", "-"], "这条 502：换一条接着做")
        let asked = await set("")
        same(asked.filter { $0.hasPrefix("B") && $0.hasSuffix("Public") }.count, 1, "两处一起发现的只问一轮")
        same(asked.filter { $0.contains("Authenticate") }.count, 0, "不用重新登录")
        same([now().base, now().id], [b + "/emby", id], "换到了乙，编号没变")
        T.ok(poster().hasPrefix(b + "/emby/"), "海报跟着换", poster())
        T.ok(ExternalImageTrust.http(for: URL(string: a + "/emby/x.jpg")!) != nil && ExternalImageTrust.http(for: URL(string: "http://127.0.0.1:1/x.jpg")!) == nil, "图片的出口每条线路都认")
        _ = await set("B=502")
        same(await code { try await store.libraries(id) }, "http 502", "都不通")
        _ = await set("")
        same(await code { try await store.libraries(id) }, "http 502", "一分钟里再来")
        T.ok(!(await set("A=&B=")).contains { $0.hasPrefix("A") }, "一分钟最多问一轮")
        store.use(line: a + "/emby", on: id); await settled(id)
        same(now().base, a + "/emby", "人挑的")
        store.remove(line: a + "/emby", from: id); same(now().routes.count, 3, "正在用的不能删")
        store.remove(line: c + "/emby", from: id); store.remove(line: b + "/emby", from: id); same(now().lines, nil, "只剩一条就不记了")
        same(await store.offered(id).map { "\($0.name ?? "-") \($0.base)" }, ["乙 \(b)"], "服务器列着的，已经有的不算")

        // ── 改地址不用重输密码 ──
        let at = try! await ExternalConnect.find(.emby, address: b, device: device), stranger = try! await ExternalConnect.find(.emby, address: c, device: device)
        let again = try? await store.signIn(at, username: "me ", password: "", editing: now())
        same(again?.server.id, id, "同一台：用存着的")
        _ = await set("")
        let no = try? await store.signIn(stranger, username: "me", password: "", editing: now()), nor = try? await store.signIn(at, username: "she", password: "", editing: now())
        T.ok(no == nil && nor == nil, "换了服务器、换了用户：要重新输")
        same(await set(""), [], "没拿去试")

        // ── 令牌作废、密码没变：自动登录一次 ──
        _ = await set("token=new1")
        same(await code { try await store.libraries(id) }, "-", "令牌作废")
        same(await set("").filter { $0.contains("Authenticate") }.count, 1, "登录一次")
        // ── 密码改了：只试一次，记住 ──
        _ = await set("token=new2&pass=q")
        same(await code { try await store.libraries(id) }, "sign-in", "密码改了")
        same(await set("").count, 2, "一个 401、一次登录")
        same(await code { try await store.libraries(id) }, "sign-in", "再来")
        same(await code { try await store.open(ExternalPath.file(id, "1"), name: "x.mkv") }, "sign-in", "放片")
        store.refresh(force: true); await settled(id)
        same(await set(""), [], "往后一个请求都不发")
        store.signedOut(); store.signedIn("u1")
        same([store.needsHand(id), store.reachable.isEmpty, store.keepsPassword(id)], [true, true, false], "重开 App 也记得")
        _ = await T.wait(5) { store.ready }
        store.refresh(id); await settled(id)
        same(await set(""), [], "重开以后也不发")
        let fixed = try! await store.signIn(try! await ExternalConnect.find(.emby, address: a, device: device), username: "me", password: "q", editing: now())!
        store.add(fixed.server, secret: fixed.secret); await settled(id)
        same(store.status[id], .idle, "重新输了密码")
        // ── 账户锁着：歇一刻钟 ──
        _ = await set("token=new3&login=403")
        same(await code { try await store.libraries(id) }, ExternalError.denied.code, "登录被挡")
        _ = await set("login=")
        same(await code { try await store.libraries(id) }, ExternalError.denied.code, "一刻钟里不再试")
        same(await set(""), [], "不发请求")
        T.ok(store.needsHand(id) && store.keepsPassword(id), "密码还留着")

        // ── 搬了家（明文的不自动跟）──
        store.add(now(), secret: ExternalSecret(password: "q", token: "x")); await settled(id)
        _ = await set("A=moved")
        same(await code { try await store.libraries(id) }, "moved", "指到了别的主机")
        same(store.status[id], .failed(.moved(env["MOVED"]! + "/emby")), "新地址记下了")
        same(await set("A=").filter { $0.contains("Authenticate") }.count, 0, "密码没跟过去")

        // ── 强制 https ──
        if let s = env["SECURE"] {
            store.add(now(), secret: ExternalSecret(password: "q", token: "x")); await settled(id)
            _ = await set("A=secure")
            store.refresh(id); await settled(id)
            same(store.status[id], .idle, "跳到 https 读得成")
            same(now().base, s + "/emby", "往后直接走 https")
            T.ok(poster().hasPrefix(s + "/emby/"), "海报也是", poster())
            _ = await set("")
            store.refresh(id); await settled(id)
            T.ok(!(await set("")).contains { $0.hasPrefix("A") }, "不再先走一遍明文")
        }
        print("login: \(T.pass) passed, \(T.fail) failed")
        exit(T.fail == 0 ? 0 : 1)
    }
}
