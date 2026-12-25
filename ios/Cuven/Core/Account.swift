import Foundation
import LocalAuthentication
import Security
import Observation

// MARK: - Cuven 账户：登录状态（后端 security.cuven.us，接口和令牌见 Security.swift）
//
// · 登录名只用电子邮件；姓名只是显示用（可以重名，随时改）。本机记的 AccountSession 只有「是谁」，令牌另放（TokenBroker）。
// · 旧的 check.cuven.us 账户不迁移（用户选了「全新开始」）：旧版留在钥匙串里的登录状态解不出来（没有账户编号），
//   第一次打开新版时连同旧的设备令牌、旧的面容 ID 那一项、本机的旧映射一起清掉，回到登录页。
// · 面容 ID 快速登录：开了的账户退出登录时把登录「停着」（Security.swift），登录页用面容 ID 一解锁就回来；没开就在后端登出。
// · 后端说这台设备已经登出（在别的设备上登出了它、改了密码、账户被停用）：本机也退出，登录页第一行说为什么。

// MARK: 钥匙串

enum Keychain {
    private static let service = "us.cuven.tv.account"

    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    @discardableResult
    static func set(_ data: Data, account: String, biometric: Bool = false) -> Bool {
        // 已经有的原地换掉：先删再加的话，中间那一下别处读到的是「没有」，App 恰好在这时被关掉就真没了
        if !biometric, SecItemUpdate(query(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary) == errSecSuccess { return true }
        delete(account: account)
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
        ]
        if biometric {
            guard let ac = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, .biometryCurrentSet, nil) else { return false }
            q[kSecAttrAccessControl as String] = ac
        } else {
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        }
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }

    static func get(account: String, context: LAContext? = nil) -> Data? {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        if let context { q[kSecUseAuthenticationContext as String] = context }
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }

    static func delete(account: String) {
        SecItemDelete(query(account) as CFDictionary)
    }

    /// 有这一项，只是现在读不了：手机重启以后还没解过锁。和「没有」是两回事，不能当成没登录去清
    static func locked(account: String) -> Bool {
        var q = query(account)
        q[kSecReturnData as String] = true
        return SecItemCopyMatching(q as CFDictionary, nil) == errSecInteractionNotAllowed
    }

    /// 手机重启以后、第一次解锁以前就被系统叫起来了：钥匙串、设置、文件这时都读不了。
    /// 两样要同时成立，解过锁以后不可能都成立：App 自己的设置文件在、却读不出来；这个进程是预热出来的，或者钥匙串里的登录锁着
    static var sealed: Bool {
        guard let id = Bundle.main.bundleIdentifier, let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first else { return false }
        let plist = library.appendingPathComponent("Preferences/\(id).plist")
        guard FileManager.default.fileExists(atPath: plist.path), (try? Data(contentsOf: plist)) == nil else { return false }
        // last-session：登录过就一直在，退出登录了也认得出（面容 ID 停着的那份登录不能在这时清掉）
        return ProcessInfo.processInfo.environment["ActivePrewarm"] == "1" || ["session", TokenBroker.item, "last-session"].contains { locked(account: $0) }
    }
}

// MARK: 密码规矩（和后端 passwordIssue、早期访问表单同一条）

enum PasswordRule {
    /// 8 个字符以上、有字母和数字
    static func lettersAndDigits(_ p: String) -> Bool {
        p.count >= 8 && p.range(of: "[A-Za-z]", options: .regularExpression) != nil && p.range(of: "[0-9]", options: .regularExpression) != nil
    }

    /// 再要一个大写字母或一个特殊字符（用户要求）
    static func upperOrSymbol(_ p: String) -> Bool {
        p.contains { $0.isUppercase } || p.contains { !$0.isLetter && !$0.isNumber && !$0.isWhitespace }
    }

    static func isStrong(_ p: String) -> Bool { lettersAndDigits(p) && upperOrSymbol(p) && p.count <= 200 }

    /// 设定新密码那一页的提示（灰字）。用的时候再算：换了界面语言跟着变
    static var hint: String { L("密码至少 8 个字符，需包含字母和数字，以及一个大写字母或符号。") }

    /// 不合规矩时说缺哪一样
    static func issue(_ p: String) -> String? {
        if p.count < 8 { return L("密码至少需要 8 个字符") }
        if !lettersAndDigits(p) { return L("密码需包含字母和数字") }
        if !upperOrSymbol(p) { return L("还需要一个大写字母或符号") }
        if p.count > 200 { return L("密码过长") }
        return nil
    }
}

// MARK: 登录状态

/// 本机记的「是谁」（钥匙串「session」）。令牌不在这里（TokenBroker）：换令牌不会让界面跟着刷新
struct AccountSession: Codable, Equatable, Sendable {
    /// 显示的姓名（以前是用户名；登录名现在是电子邮件）
    var username: String
    var email: String
    /// password | otp | reset | pair | faceid | demo
    var method: String
    var at: Date
    /// 后端的账户编号：本机缓存（头像、资料、同步）都按它分人。旧版留下的登录状态没有它 → 解不出来 → 当作没登录
    var userId: String
    /// 自己的照片在 R2 里的 etag（没有是 nil）
    var avatar: String?

    var key: String { userId }
}

/// 生物识别的结果：登录页分开说——取消了、没通过、这台设备用不了
enum BiometricOutcome { case ok, cancelled, failed, unavailable }

@MainActor
@Observable
final class AccountStore {
    /// 后端说这台设备被登出时（TokenBroker 在后台）找得到它
    private static weak var current: AccountStore?

    private(set) var session: AccountSession?
    private(set) var avatarURL: URL?
    /// 本机为哪个账户（电子邮件）开了面容 ID 快速登录
    private(set) var faceIDUser: String? = UserDefaults.standard.string(forKey: "cuven_faceid_email")
    /// 被后端登出的原因：登录页第一行说一次
    var signOutNotice: String?
    /// 启动时钥匙串有登录状态、却读不了（Keychain.locked）
    @ObservationIgnored private var waiting = false

    /// 演示数据 / UI 测试不需要登录（-CuvenSkipLogin 只在 Debug 构建里认）
    let loginRequired: Bool

    private static let faceIDKey = "cuven_faceid_email"
    /// 停着的登录是谁的：「账户编号 | 设备编号 | 电子邮件」（不是机密；要面容 ID 才能读的是令牌本身）
    private static let parkedKey = "cuven_parked_login"
    private static let migratedKey = "cuven_security_v1"

    init() {
        #if DEBUG
        let skip = UserDefaults.standard.bool(forKey: "CuvenSkipLogin")
        #else
        let skip = false
        #endif
        loginRequired = !(DemoData.enabled || skip)
        waiting = Keychain.locked(account: "session") || Keychain.locked(account: TokenBroker.item)
        if !waiting { Self.dropLegacy() }
        if let s = Self.kept() {
            session = s
        } else if !waiting {
            // 没有（或对不上）登录状态：钥匙串里剩下的刷新令牌也不留（不然同步会拿它替一个没登录的人干活）
            Keychain.delete(account: "session")
            TokenBroker.store(nil)
        }
        if !loginRequired && session == nil && DemoData.enabled {
            session = AccountSession(username: "演示账户", email: "", method: "demo", at: Date(), userId: "demo")
        }
        Self.current = self
    }

    /// 钥匙串里的登录状态：是谁、令牌是不是同一个人的
    private static func kept() -> AccountSession? {
        guard let d = Keychain.get(account: "session"), let s = try? JSONDecoder().decode(AccountSession.self, from: d),
              let r = TokenBroker.stored(), r.userId == s.userId else { return nil }
        return s
    }

    /// 回到前台：启动那一刻钥匙串还读不了的（waiting），这时接上
    func resume() {
        guard waiting, session == nil, let s = Self.kept() else { return }
        waiting = false
        session = s
        // 主页出来时还当成没登录：自己的服务器、朋友分享的、同步，这时一起接上
        CloudSync.shared.signedIn(s.userId)
        ExternalStore.shared.signedIn(s.userId)
    }

    /// 旧版（check.cuven.us）留下的：第一次打开新版时清掉一次
    private static func dropLegacy() {
        let d = UserDefaults.standard
        guard !d.bool(forKey: migratedKey) else { return }
        d.set(true, forKey: migratedKey)
        if let s = Keychain.get(account: "session"), (try? JSONDecoder().decode(AccountSession.self, from: s)) == nil {
            Keychain.delete(account: "session")
        }
        Keychain.delete(account: "pair-device")
        Keychain.delete(account: TokenBroker.parkedItem)
        for key in ["cuven_faceid_user", "cuven_last_user", "cuven_profile_cache_v1"] { d.removeObject(forKey: key) }
        for key in d.dictionaryRepresentation().keys where key.hasPrefix("cuven_emailmap_") { d.removeObject(forKey: key) }
    }

    var isLoggedIn: Bool { session != nil }
    /// 演示账户的名字是本机写下的那一句中文（存成数据），显示时跟着界面语言走；真账户的姓名是用户自己起的，原样显示
    var displayName: String {
        guard let s = session else { return "" }
        return s.method == "demo" ? L10n.t(s.username) : s.username
    }

    // MARK: 登录、退出

    /// 登录成功（登录页最后一步、光学配对拿到令牌时）：令牌进钥匙串、写登录状态
    func signIn(_ t: SecurityAPI.Tokens, method: String) {
        let s = AccountSession(username: t.user.name, email: t.user.email.lowercased(), method: method, at: Date(),
                               userId: t.user.id, avatar: t.user.avatar)
        TokenBroker.install(t)
        Self.dropPreviousSession(t)
        // 停着的那一项：就是这一条（面容 ID 登录）→ 已经挪回来了；是这个账户以前停着的另一条 → 后端登出它，不留一条没人用的
        if let parked = Self.parked, parked.userId == s.userId {
            Keychain.delete(account: TokenBroker.parkedItem)
            UserDefaults.standard.removeObject(forKey: Self.parkedKey)
            if parked.sessionId != t.sessionId {
                let old = parked.sessionId
                Task { _ = await SecurityAPI.removeDevice(old) }
            }
        }
        persist(s)
        UserDefaults.standard.set(s.email, forKey: "cuven_last_email")
        signOutNotice = nil
        CloudSync.shared.signedIn(s.userId)
        ExternalStore.shared.signedIn(s.userId)
        Task { await refreshAvatar() }
    }

    /// 这台设备上一次登录的那一条（钥匙串，只留在这台设备上、不同步）
    private static let lastSessionItem = "last-session"

    /// 换了一条登录：这台设备上一次登录留下的那一条（同一个账户）后端登出它——重装、令牌丢了、退出时没连上，
    /// 那一条都没人用了，留着「登录的设备」里同一台就列好几条（用户截图）。面容 ID 停着的那一条下面单独处理（同一条就不动）
    private static func dropPreviousSession(_ t: SecurityAPI.Tokens) {
        struct Last: Codable { var userId: String; var sessionId: String }
        if let d = Keychain.get(account: lastSessionItem), let last = try? JSONDecoder().decode(Last.self, from: d),
           last.userId == t.user.id, last.sessionId != t.sessionId, last.sessionId != parked?.sessionId {
            let old = last.sessionId
            Task { _ = await SecurityAPI.removeDevice(old) }
        }
        if let d = try? JSONEncoder().encode(Last(userId: t.user.id, sessionId: t.sessionId)) {
            _ = Keychain.set(d, account: lastSessionItem)
        }
    }

    func signOut() {
        guard let s = session else { return }
        if s.method != "demo" {
            let sid = TokenBroker.stored()?.sessionId ?? ""
            if faceIDUser == s.email, biometryAvailable, TokenBroker.park(s) {
                // 面容 ID 快速登录开着：不在后端登出，停着（登录页面容 ID 一解锁就回来）
                UserDefaults.standard.set(Self.parkedRecord(userId: s.userId, sessionId: sid, email: s.email), forKey: Self.parkedKey)
            } else {
                let state = TokenBroker.stored()
                TokenBroker.store(nil)
                Task { await TokenBroker.shared.logout(state) }
            }
        }
        clearLocal()
    }

    /// 本机的登录状态、头像、资料缓存、同步的待传队列都清掉（网页版 clearLogin）
    private func clearLocal() {
        Keychain.delete(account: "session")
        session = nil
        avatarURL = nil
        ProfileStore.shared.reset()
        AvatarCache.shared.clear()
        CloudSync.shared.signedOut()
        ExternalStore.shared.signedOut()
        Telemetry.shared.forget()
        UsageReporter.shared.forget()
        TrackMemory.shared.forgetAll()
        PlayerDiagnostics.applyAccess(false)
    }

    /// 后端说这台设备已经登出 / 账户停用（TokenBroker 调）：本机也退出，登录页说为什么
    static func remoteSignedOut(_ f: SecurityAPI.Failure) {
        guard let store = current, store.session != nil, store.session?.method != "demo" else { return }
        store.signOutNotice = f.code == "account_disabled" ? L("此账户已停用。") : L("这台设备已退出登录。请重新登录。")
        store.clearLocal()
    }

    /// 换令牌时后端带回来的账户（别的设备上改了姓名、电子邮件、照片）：跟着换
    static func refreshed(_ user: SecurityAPI.User) {
        guard let store = current, var s = store.session, s.userId == user.id else { return }
        let email = user.email.lowercased()
        guard s.username != user.name || s.email != email || s.avatar != user.avatar else { return }
        let changedAvatar = s.avatar != user.avatar
        s.username = user.name
        if s.email != email {
            if store.faceIDUser == s.email { store.setFaceIDUser(email) }
            s.email = email
        }
        s.avatar = user.avatar
        store.persist(s)
        if changedAvatar { Task { await store.refreshAvatar(force: true) } }
    }

    private static func parkedRecord(userId: String, sessionId: String, email: String) -> String {
        [userId, sessionId, email].joined(separator: "|")
    }

    /// 停着的登录（没有 = nil）
    private static var parked: (userId: String, sessionId: String, email: String)? {
        guard let r = UserDefaults.standard.string(forKey: parkedKey) else { return nil }
        let p = r.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard p.count == 3, !p[0].isEmpty else { return nil }
        return (p[0], p[1], p[2])
    }

    // MARK: 资料变了（账户页改姓名、电子邮件、照片）

    /// 改了电子邮件：登录状态、面容 ID 快速登录记的那一个都换成新的
    func updateEmail(_ raw: String) {
        guard var s = session else { return }
        let email = raw.trimmingCharacters(in: .whitespaces).lowercased()
        guard !email.isEmpty, email != s.email else { return }
        if faceIDUser == s.email { setFaceIDUser(email) }
        s.email = email
        persist(s)
        UserDefaults.standard.set(email, forKey: "cuven_last_email")
    }

    /// 改了姓名：只是显示的名字（登录名是电子邮件），面容 ID 快速登录照常
    func applyRename(to newName: String) {
        guard var s = session, !newName.isEmpty, s.username != newName else { return }
        s.username = newName
        persist(s)
    }

    /// 传了新照片：记下 etag（头像地址跟着换）
    func applyAvatarTag(_ etag: String?) {
        guard var s = session, s.avatar != etag else { return }
        s.avatar = etag
        persist(s)
    }

    /// 账户页存了新照片（ProfileStore 调）
    static func avatarTagChanged(_ etag: String?) {
        current?.applyAvatarTag(etag)
    }

    private func persist(_ s: AccountSession) {
        if let d = try? JSONEncoder().encode(s) { Keychain.set(d, account: "session") }
        session = s
    }

    // MARK: 头像

    /// 头像：资料（R2 的 profile 集合）里选的默认头像或自己的照片；拉下来存在本机（AvatarCache：用户要求「预先在设备上缓存头像，
    /// 仅在确认没有头像时才回退成默认头像兜底」）。资料没读到（断网之类）不算确认：本机已有头像就不动
    func refreshAvatar(force: Bool = false) async {
        guard let s = session else { return }
        let key = s.key
        let profile = ProfileStore.shared
        profile.bind(key, avatarTag: s.avatar)
        let avatars = AvatarCache.shared
        avatars.bind(key)
        let fallback = ProfileAPI.presetURL(ProfileAvatar.defaultID)
        guard profile.syncEnabled, s.method != "demo" else {
            // 演示数据：本地画的头像（选了几号就是几号），不连网
            await avatars.refresh(profile.avatarURL ?? fallback, for: key, fallback: nil, force: force)
            return
        }
        if avatarURL == nil, let cached = profile.knownAvatarURL { avatarURL = cached }
        let confirmed: URL? = await profile.refreshSettings(for: key) ? profile.avatarURL : nil
        guard session?.key == key else { return }
        if let confirmed { avatarURL = confirmed }
        guard let target = confirmed ?? (avatars.avatar(for: key) == nil ? avatarURL : nil) else { return }
        await avatars.refresh(target, for: key, fallback: fallback, force: force)
    }

    /// 账户页换了头像：主页右上、账户页头部跟着换
    func applyAvatar(_ url: URL?) {
        avatarURL = url
    }

    // MARK: 面容 ID 快速登录

    var biometryAvailable: Bool {
        var err: NSError?
        return LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err)
    }

    /// 这台设备的生物识别是哪一种。biometryName 跟着界面语言变，不能拿来比：要分情况的地方（符号、说「面容」还是「指纹」）看这个
    var biometryType: LABiometryType {
        let c = LAContext()
        _ = c.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        return c.biometryType
    }

    var biometryName: String {
        switch biometryType {
        case .touchID: return L("触控 ID")
        case .opticID: return L("光学 ID")
        default: return L("面容 ID")
        }
    }

    /// 这个电子邮件的账户在本机停着、可以用面容 ID 回来
    func canQuickLogin(_ email: String) -> Bool {
        let e = email.lowercased()
        return faceIDUser == e && Self.parked?.email == e && biometryAvailable
    }

    private func setFaceIDUser(_ email: String?) {
        faceIDUser = email
        if let email { UserDefaults.standard.set(email, forKey: Self.faceIDKey) } else { UserDefaults.standard.removeObject(forKey: Self.faceIDKey) }
    }

    /// 开启：先验一次生物识别，记下是哪个账户（登录流程里还没写登录状态时传进来）。令牌在退出登录那一刻才停进受保护的那一项
    @discardableResult
    func enableFaceID(for pending: AccountSession? = nil) async -> BiometricOutcome {
        guard let s = pending ?? session, s.method != "demo" else { return .unavailable }
        let ctx = LAContext()
        do {
            guard try await ctx.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics,
                                               localizedReason: L("开启后，下次轻点一下即可登录 Cuven max")) else { return .failed }
        } catch {
            return Self.outcome(error)
        }
        // 停着的是别的账户：本机只记一个账户的快速登录，那一条用不上了
        if let parked = Self.parked, parked.userId != s.userId {
            Keychain.delete(account: TokenBroker.parkedItem)
            UserDefaults.standard.removeObject(forKey: Self.parkedKey)
        }
        setFaceIDUser(s.email.lowercased())
        return .ok
    }

    func disableFaceID() {
        setFaceIDUser(nil)
        if session == nil || Self.parked?.userId == session?.userId {
            Keychain.delete(account: TokenBroker.parkedItem)
            UserDefaults.standard.removeObject(forKey: Self.parkedKey)
        }
    }

    enum QuickLogin {
        case ok(SecurityAPI.Tokens)
        case biometric(BiometricOutcome)
        /// 停着的登录在后端已经没了（别处登出了它、改过密码、90 天没用）
        case expired
        case failed(SecurityAPI.Failure)
    }

    /// 面容 ID 快速登录：验过以后取出停着的登录、换一对新令牌。这里不写登录状态——登录页先放完成功的那一段，最后一步才 signIn
    func faceIDLogin() async -> QuickLogin {
        let ctx = LAContext()
        ctx.localizedReason = L("登录 Cuven max")
        do {
            guard try await ctx.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics,
                                               localizedReason: L("登录 Cuven max")) else { return .biometric(.failed) }
        } catch {
            return .biometric(Self.outcome(error))
        }
        guard let d = Keychain.get(account: TokenBroker.parkedItem, context: ctx),
              let parked = try? JSONDecoder().decode(ParkedLogin.self, from: d) else {
            UserDefaults.standard.removeObject(forKey: Self.parkedKey)
            return .expired
        }
        switch await TokenBroker.shared.restore(parked) {
        case .success(let t):
            return .ok(t)
        case .failure(let f):
            if f.status == 401 {
                UserDefaults.standard.removeObject(forKey: Self.parkedKey)
                return .expired
            }
            return .failed(f)
        }
    }

    /// 系统的生物识别错误 → 登录页分开说的三种情况
    private static func outcome(_ error: Error) -> BiometricOutcome {
        guard let e = error as? LAError else { return .unavailable }
        switch e.code {
        case .userCancel, .appCancel, .systemCancel, .userFallback: return .cancelled
        case .authenticationFailed: return .failed
        default: return .unavailable
        }
    }
}
