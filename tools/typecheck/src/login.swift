// 登录、权限、换线路：App 自己的 ExternalStore 对着假的 Emby（tests/login.mjs）走一遍
import Foundation
import FoundationNetworking

@MainActor enum LoginCheck {
    /// 平时空着手要图；不给的才带上自己的登录，以后直接带着；带着也不给的不反复试；跳到别的主机不带
    static func art(_ store: ExternalStore, _ id: String, _ set: (String) async -> [String], _ same: ([String], [String], String) -> Void) async {
        let base = store.server(id)!.base
        func get(_ n: Int) async -> String { await ExternalImageTrust.fetch(URL(string: "\(base)/Items/\(n)/Images/Primary?tag=x")!, limit: 1 << 20).map { "\($0.1.statusCode)" } ?? "-" }
        func asked(_ q: String = "") async -> [String] { await set(q).filter { $0.contains(" 图 ") }.map { String($0.dropFirst(2)) } }
        _ = await asked()
        same([await get(1)] + (await asked("art=login")), ["200", "图 空着手"], "原版的：空着手就给")
        same([await get(2)] + (await asked()), ["200", "图 空着手", "图 带着登录"], "要登录的：不给，带上自己的再要一次")
        same([await get(3)] + (await asked()), ["200", "图 带着登录"], "这台以后直接带着")
        /// 重新登录一次：名单跟着重摆。clean：连记着的「这台要登录」也忘掉
        func again(clean: Bool) async {
            if clean { ExternalImageTrust.set([]) }
            store.add(store.server(id)!, secret: ExternalSecret(password: "p", token: "t0"))
            _ = await T.wait(20) { store.status[id] != .syncing }
        }
        await again(clean: false)
        _ = await asked("art=shut")
        same([await get(4)] + (await asked()), ["403", "图 带着登录"], "带着也不给：不再多要一次")
        await again(clean: true)
        _ = await asked()
        same([await get(5)] + (await asked()), ["403", "图 空着手", "图 带着登录"], "头一回就两样都不给")
        same([await get(6)] + (await asked("art=away")), ["403", "图 空着手"], "十分钟里只空着手要")
        await again(clean: true)
        _ = await asked()
        same([await get(7)] + (await set("art=")).filter { $0.hasPrefix("别处") }, ["401", "别处 图 空着手", "别处 图 空着手"], "跳到别的主机：登录不跟过去")
    }

    /// 真的服务器：中间隔着两个计数的反代（两条线路），账户的样子由 tests/login.mjs 拿管理员去改
    static func real(_ env: [String: String]) async {
        let ctl = env["LOGIN"]!, a = env["LINE_A"]!, b = env["LINE_B"]!, kind = ExternalKind(rawValue: env["REAL"]!)!, store = ExternalStore.shared, who = env["WHO"]!
        for d in UserDefaults.standard.dictionaryRepresentation().keys where d.hasPrefix("cuven") { UserDefaults.standard.removeObject(forKey: d) }
        func set(_ q: String) async -> [String] {
            let (d, _) = try! await URLSession.shared.data(from: URL(string: "\(ctl)/?\(q)")!)
            return (try? JSONDecoder().decode([String].self, from: d)) ?? []
        }
        func code<X>(_ body: () async throws -> X) async -> String { do { _ = try await body(); return "-" } catch { return (error as? ExternalError)?.code ?? "\(error)" } }
        func same<X: Equatable>(_ x: X, _ y: X, _ n: String) { T.ok(x == y, "\(env["TAG"]!)：\(n)", "得到 \(x)，应是 \(y)") }
        store.attach(AppModel(), user: "u1")
        func connect(_ pass: String) async -> String {
            await code {
                let d = try await store.signIn(try await ExternalConnect.find(kind, address: a, device: ExternalStore.device), username: who, password: pass, editing: nil)!
                store.add(d.server, secret: d.secret)
                _ = await T.wait(20) { store.status[d.server.id] != .syncing }
            }
        }
        same(await connect("p1"), "-", "连上")
        guard let id = store.servers.first?.id else { print("login: \(T.pass) passed, \(T.fail) failed"); exit(1) }
        func plays() -> Bool? { store.server(id)?.policy?.plays }
        func again() async { store.refresh(id); _ = await T.wait(20) { store.status[id] != .syncing }; try? await Task.sleep(nanoseconds: 100_000_000) }
        same([plays(), store.status[id] == .idle], [true, true], "清单、权限")
        _ = await set("plays=false"); await again()
        same(plays(), false, "关了播放，刷新一次就知道")
        let film = ExternalPath.file(id, store.catalogs[id]?.movies.first?.files.first?.key ?? "?")
        same(await code { try await store.open(film, name: "x.mkv") }, ExternalError.refused.code, "不许放")
        _ = await set("plays=true"); await again()
        same(await code { try await store.open(film, name: "x.mkv") }, "-", "又许了，放得了")
        // 换线路
        let other = try! await ExternalConnect.find(kind, address: b, device: ExternalStore.device)
        store.add(line: ExternalLine(base: other.base, name: "乙"), to: id)
        _ = await set("down=A")
        same(await code { try await store.open(film, name: "x.mkv") }, "-", "这条断了：在另一条上放")
        same(store.server(id)?.base, other.base, "换过去了")
        T.ok(await set("down=").contains { $0.hasPrefix("B") }, "走的是乙")
        store.use(line: store.server(id)!.routes[0].base, on: id); _ = await T.wait(20) { store.status[id] != .syncing }
        // 停用
        _ = await set("off=true"); _ = await set("")
        // 4.7 停用、改密码以后，已经发出去的令牌照样能用：只看登录那一步
        let lasting = store.server(id)?.version?.hasPrefix("4.7") == true
        if !lasting {
            same(await code { try await store.libraries(id) }, ExternalError.denied.code, "停用了")
            same(await code { try await store.libraries(id) }, ExternalError.denied.code, "再来")
        }
        let sent = await set("").count
        T.ok(lasting || sent <= 2, "\(env["TAG"]!)：停用以后不反复试", sent)
        same(await connect("p1"), ExternalError.denied.code, "停用的账户来登录")
        _ = await set("off=false")
        same(await connect("p1"), "-", "又能用了，重新登录")
        // 改密码
        _ = await set("pass=p2"); _ = await set("")
        if !lasting {
            same(await code { try await store.libraries(id) }, "sign-in", "密码改了")
            _ = await code { try await store.libraries(id) }; _ = await code { try await store.open(film, name: "x.mkv") }
            same(await set("").filter { $0.contains("Authenticate") }.count, 1, "旧密码只试一次")
        }
        same([await connect("bad"), await connect("p2")], ["sign-in", "-"], "输错、输对")
        if kind == .jellyfin { await codes(env, id, set, code, same) }
        print("login: \(T.pass) passed, \(T.fail) failed")
        exit(T.fail == 0 ? 0 : 1)
    }

    /// 换了网络换回最该用的那条：平常一个请求都不多发
    private static func nets(_ store: ExternalStore, _ id: String, _ two: ExternalLine, _ set: (String) async -> [String], _ now: () -> ExternalServer,
                             _ code: (() async throws -> [ExternalRoot]) async -> String, _ settled: (String) async -> Void) async {
        func same<X: Equatable>(_ x: X, _ y: X, _ n: String) { T.ok(x == y, "换网络：" + n, "得到 \(x)，应是 \(y)") }
        // 只看怎么挑的
        let home = ExternalLine(base: "http://192.168.1.5:8096/emby"), one = ExternalLine(base: "https://a.example.com/emby"), fast = ExternalLine(base: "https://b.example.com/emby"), all = [one, home, fast]
        var r = ExternalRoutes()
        func wish(_ now: ExternalLine, _ net: String, _ missed: Set<String> = []) -> ExternalLine? { r.wish(all, now: now.base, net: net, missed: missed) }
        same([wish(one, "wifi-1"), wish(home, "wifi-1"), wish(one, "cellular"), wish(home, "cellular")], [home, nil, nil, one], "在家用家里的，出门用外面的")
        same(wish(one, "wifi-1", [home.base]), nil, "家里那条问过几次都不通：不再问")
        r.took = [one.base: 90, fast.base: 20, home.base: 3]
        same([wish(home, "cellular"), wish(one, "cellular"), wish(one, "wifi-1", [home.base])], [fast, fast, fast], "量过的用最快的")
        r.best = ["cellular": one.base, "wifi-1": fast.base]
        same([wish(fast, "cellular"), wish(one, "cellular"), wish(home, "wifi-1"), wish(one, "wifi-2", [home.base])], [one, nil, nil, fast], "记着的在前")
        r.best["cellular"] = home.base
        same(wish(one, "cellular"), home, "蜂窝上用通过家里的地址（回家的 VPN）")
        r.hand = ExternalRoutes.Hand(base: one.base, net: "wifi-1")
        same([wish(one, "wifi-1"), wish(one, "wifi-2")], [nil, home], "人挑的，换了网络才不算")
        same(r.order([home, fast, one], net: "cellular").map(\.base), [home, fast, one].map(\.base), "挨个问：记着的在前")
        r.best = [:]
        same(r.order([home, fast, one], net: "cellular").map(\.base), [fast, one, home].map(\.base), "用蜂窝时家里的在最后")
        same(["http://10.0.0.2", "http://nas.local:8096", "http://[fd00::1]:8096", "http://100.70.1.2:8096", "https://nas.tail1.ts.net", "https://example.com"].map(ExternalNet.isHome), [true, true, true, false, false, false], "哪些是家里的")

        // 对着假的走一遍：a 是人挑的，正在用
        let a = now().base, b = two.base
        func net(_ k: NetworkPath.Kind) async { store.networkChanged(NetworkPath(online: true, kind: k, expensive: false, constrained: false)); try? await Task.sleep(nanoseconds: 1_900_000_000) }
        func ask() async -> String { await code { try await store.libraries(id) } }
        store.trips.reset()
        _ = await set("A=&B=")
        await net(.cellular)
        same(await set(""), [], "头一次知道网络：手上这条就行")
        store.use(line: b, on: id); await settled(id); store.use(line: a, on: id); await settled(id)
        _ = await set("A=502")
        same([await ask(), now().base], ["-", b], "挑的那条不通：换")
        _ = await set("A=")
        store.appActive(); try? await Task.sleep(nanoseconds: 400_000_000)
        same([now().base, now().id], [a, id], "好了，回到前台就换回去")
        same(await set("").filter { $0.hasSuffix("Public") }.map { String($0.prefix(1)) }, ["A"], "只问了一条、一次")
        T.ok(ExternalImageTrust.http(for: URL(string: a + "/x.jpg")!) != nil && store.catalogs[id]?.movies.first?.images?.poster?.hasPrefix(a) == true, "海报也换回去")
        _ = await set("A=502"); same([await ask(), now().base], ["-", b], "又不通了"); _ = await set("A=")
        store.homeward(); try? await Task.sleep(nanoseconds: 300_000_000)
        same([await set("").filter { $0.hasPrefix("A") }.count, now().base == b ? 1 : 0], [0, 1], "五分钟里不再问")
        for l in [a, b] { store.use(line: l, on: id); await settled(id) }
        _ = await set("")
        store.trips.reset(asked: true); store.homeward(); try? await Task.sleep(nanoseconds: 300_000_000)
        same([await set("").filter { $0.hasSuffix("Public") }.count, now().base == b ? 1 : 0], [0, 1], "人挑的：不换掉它")
        await net(.wifi)
        same(now().base, a, "换了网络，人挑的不算了：家里的地址")
        _ = await set("A=502"); _ = await ask(); same(now().base, b, "出错换走")
        store.trips.reset(asked: true); store.homeward(); try? await Task.sleep(nanoseconds: 300_000_000)
        same(now().base, b, "那条还不通：留在能用的这条")
        _ = await set("A=")
        store.networkChanged(NetworkPath(online: false, kind: .wifi, expensive: false, constrained: false)); _ = await set("")
        store.trips.reset(asked: true); store.homeward()
        same(await set(""), [], "断着网不问")
        store.use(line: a, on: id); await settled(id)

        // 清单正读到一半，换回去了：图片的地址也跟着换
        _ = await set("late=A"); store.refresh(id); try? await Task.sleep(nanoseconds: 200_000_000)
        store.adopt(id, two); await settled(id); try? await Task.sleep(nanoseconds: 100_000_000)
        T.ok(now().base == b && store.catalogs[id]?.movies.first?.images?.poster?.hasPrefix(b) == true, "换线路：读到一半换的，海报的地址也是新的", store.catalogs[id]?.movies.first?.images?.poster as Any)
        _ = await set("late="); store.use(line: a, on: id); await settled(id)

        // ── 放着放着老是卡 ──
        await net(.cellular)
        func film() -> ExternalStream { ExternalStream(url: URL(string: now().base + "/Videos/1/stream")!, headers: ["X-Emby-Token": "t0"], container: "mkv", size: 1 << 30) }
        store.use(line: b, on: id); await settled(id); store.use(line: a, on: id); await settled(id)
        _ = await set("slow=A")
        var moved = await store.quicker(now(), film())
        same([moved, now().base == a], [false, true], "慢，可是人挑的：不动")
        await net(.wifi); store.trips.reset(asked: true)
        same(now().base, a, "换了网络")
        _ = await set("slow=AB")
        moved = await store.quicker(now(), film())
        same([moved, now().base == a], [false, true], "都慢：不动")
        moved = await store.quicker(now(), ExternalStream(url: URL(string: "http://disk.example.com/x.mkv")!, headers: [:], container: "mkv", size: nil))
        same(moved, false, "影片在网盘上的：换线路没有用")
        _ = await set("slow=A")
        moved = await store.quicker(now(), film())
        same([moved, now().base == b], [true, true], "别的明显快：换过去")
        store.trips.reset(asked: true); store.homeward(); try? await Task.sleep(nanoseconds: 300_000_000)
        same(now().base, b, "回到前台也不换回慢的那条")
        store.trips.reset(); _ = await set("slow=")
        store.use(line: a, on: id); await settled(id)
    }

    /// 使用代码登录（ExternalCode.swift）：没有存着的密码，凡是要用密码的地方都得有个说法
    private static func codes(_ env: [String: String], _ id: String, _ set: (String) async -> [String], _ code: (() async throws -> Any) async -> String, _ same: (String, String, String) -> Void) async {
        let store = ExternalStore.shared, kind = ExternalKind.jellyfin, who = env["WHO"]!, device = ExternalStore.device, tag = env["TAG"]!
        func ok(_ c: Bool, _ n: String, _ x: Any? = nil) { T.ok(c, "\(tag)：\(n)", x) }
        guard let a = try? await ExternalConnect.find(kind, address: env["LINE_A"]!, device: device), let b = try? await ExternalConnect.find(kind, address: env["LINE_B"]!, device: device),
              await ExternalPairing.isOffered(a, device: device), let p = try? await ExternalPairing.begin(a, device: device) else { return ok(false, "要到一个代码") }
        ok(p.code.count == 6 && p.code.allSatisfy(\.isNumber), "六位数字")
        let job = Task { try await p.wait(every: 0.3) }
        try? await Task.sleep(nanoseconds: 900_000_000)
        _ = await set("approve=\(p.code)")
        guard let d = try? await job.value else { return ok(false, "批准了就登录上") }
        ok(d.server.id == id && d.server.username == who && d.secret.password == nil && d.secret.token != nil, "还是那台、有名字、没有密码", d.server)
        store.add(d.server, secret: d.secret)
        _ = await T.wait(20) { store.status[id] != .syncing }
        same(await code { try await store.libraries(id) }, "-", "\(tag)：代码登录的能用")
        // 没人批准的到时间就算了；取消了的停下
        if let q = try? await ExternalPairing.begin(a, device: device) { let r = try? await q.wait(every: 0.2, life: 0.7); ok(r == nil, "没人批准") }
        if let q = try? await ExternalPairing.begin(a, device: device) {
            let j = Task { try await q.wait(every: 0.2) }
            j.cancel()
            same(await code { try await j.value as Any }, "cancelled", "\(tag)：关掉就不等了")
        }
        // 只换地址：不用再批准一次；没收进来的也不能把正在用的令牌登出
        ok(store.keepsPassword(id), "换地址不用重新登录")
        let moved = try? await store.signIn(b, username: who, password: "", editing: store.server(id)!)
        ok(moved?.server.base == b.base && moved?.secret == store.secret(id), "令牌带到新地址上")
        moved?.discard()
        try? await Task.sleep(nanoseconds: 500_000_000)
        same(await code { try await store.libraries(id) }, "-", "\(tag)：没收进来，原来的照样能用")
        // 分享给云端的那一次：由手上这个登录批准，两边都还能用
        var cloud = EmbyClient(kind: kind, base: a.base, transport: ExternalHTTP(base: a.base, login: nil, trusted: nil), device: ExternalDevice(name: "Cuven Max Cloud", id: device.id + "-watch", version: "1"))
        same(await code { let e = try await cloud.enter(approvedBy: store.client(store.server(id)!)); (cloud.userId, cloud.token) = (e.userId, e.token); return try await cloud.libraries() }, "-", "\(tag)：云端的那一次")
        same(await code { try await store.libraries(id) }, "-", "\(tag)：手上的还在")
        await cloud.signOut()
        // 令牌作废了：问一句确定了就记下来，往后不再去碰
        _ = await set("pass=p3"); _ = await set("")
        same(await code { try await store.libraries(id) }, "sign-in", "\(tag)：令牌作废了")
        let asks = await set("")
        ok(asks.count <= 3 && !asks.contains { $0.contains("Authenticate") }, "不拿空密码去试", asks)
        same(await code { try await store.libraries(id) }, "sign-in", "\(tag)：再来")
        ok(await set("").isEmpty && !store.keepsPassword(id) && store.needsHand(id), "一个请求都不发，等人重新登录")
        ok(store.message(.signIn, id) != ExternalError.signIn.message, "不说密码不正确")
    }

    static func run(_ env: [String: String]) async {
        if env["REAL"] != nil { return await real(env) }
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
        await nets(store, id, two, set, now, code, settled)
        store.remove(line: a + "/emby", from: id); same(now().routes.count, 3, "正在用的不能删")
        store.remove(line: c + "/emby", from: id); store.remove(line: b + "/emby", from: id); same(now().lines, nil, "只剩一条就不记了")
        same(await store.offered(id).map { "\($0.name ?? "-") \($0.base)" }, ["乙 \(b)"], "服务器列着的，已经有的不算")

        // ── 取图要登录的服务器 ──
        await art(store, id, set, same)

        // ── 改地址不用重输密码 ──
        let at = try! await ExternalConnect.find(.emby, address: b, device: device), stranger = try! await ExternalConnect.find(.emby, address: c, device: device)
        let again = try? await store.signIn(at, username: "me ", password: "", editing: now())
        same(again?.server.id, id, "同一台：用存着的")
        _ = await set("")
        let no = try? await store.signIn(stranger, username: "me", password: "", editing: now()), nor = try? await store.signIn(at, username: "she", password: "", editing: now())
        T.ok(no == nil && nor == nil, "换了服务器、换了用户：要重新输")
        same(await set(""), [], "没拿去试")

        // ── 钥匙串这会儿读不出来：什么都不写，读得出来以后照旧 ──
        let whole = store.secret(id)
        ExternalVault.delete("u1", id)
        same(await code { try await store.libraries(id) }, "sign-in", "钥匙串读不出来")
        T.ok(ExternalVault.load("u1", id) == nil && !store.needsHand(id), "没把存着的盖掉")
        ExternalVault.save(whole, "u1", id)
        same(await code { try await store.libraries(id) }, "-", "读得出来了")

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
            _ = await set("A=S")
            store.refresh(id); await settled(id)
            same(store.status[id], .idle, "跳到 https 读得成")
            same(now().base, s + "/emby", "往后直接走 https")
            T.ok(poster().hasPrefix(s + "/emby/"), "海报也是", poster())
            _ = await set("")
            store.refresh(id); await settled(id)
            T.ok(!(await set("")).contains { $0.hasPrefix("A") }, "不再先走一遍明文")
            // ── 加密的搬到加密的：编号对得上，跟过去 ──
            _ = await set("S=M")
            same(await code { try await store.libraries(id) }, "-", "换了域名：接着能用")
            same(now().base, env["MOVED_TLS"]! + "/emby", "记下新的")
            same(await set("S=").filter { $0.contains("Authenticate") }.count, 0, "令牌还是那个")
        }
        print("login: \(T.pass) passed, \(T.fail) failed")
        exit(T.fail == 0 ? 0 : 1)
    }
}
