import Foundation
import LocalAuthentication
import Observation

// MARK: - 账户页：头像、设置、电子邮件、更改姓名（后端 security.cuven.us，见 Security.swift）
//
// · 设置（选的哪个默认头像、网络速度、流量概览展开、家庭卡展开）存在 R2 的集合 profile 里（CloudData）：整份以这台为准，直接盖。
// · 自己的照片：PUT /v1/me/avatar（R2，最大 5 MB），取的时候要登录（地址带 etag，换了照片地址就换）；七个默认头像 /v1/avatars/1…7。
// · 电子邮件就是登录名：换的时候验证码发到新地址（/v1/me/otp，purpose email），验过才换，原来的地址收到一封通知。
// · 改姓名前验明身份：本机的面容 ID，或者发到自己邮箱的验证码（/v1/me/otp，purpose verify）。姓名只是显示的名字，可以重名。
// 演示数据（-CuvenDemo YES）一律不连网：每个请求在发出去之前就返回失败，默认头像用本地画的图。

/// 和「使用」那边共用的两个本机设置（@AppStorage 用同样的键）：打开账户页时服务器的值为准，本机改了以后防抖 0.8 秒存回去
enum ProfileKeys {
    /// 网络速度 0…100，默认 80
    static let networkSpeed = "cuven_network_speed"
    /// 流量概览展开，默认 true
    static let trafficExpanded = "cuven_traffic_expanded"
}

/// 头像设置：默认头像（1…7，蜂窝正中的 4 号是默认）或自己上传的照片
struct ProfileAvatar: Codable, Equatable {
    var type: String
    var id: Int?

    static let defaultID = 4
    static let standard = ProfileAvatar(type: "default", id: defaultID)
    static let custom = ProfileAvatar(type: "custom", id: nil)
    static func preset(_ id: Int) -> ProfileAvatar { ProfileAvatar(type: "default", id: id) }

    var isCustom: Bool { type == "custom" }
    /// 默认头像的编号（不在 1…7 里的按 4 号）
    var presetID: Int {
        if let id, (1...7).contains(id) { return id }
        return Self.defaultID
    }

    init(type: String, id: Int?) {
        self.type = type
        self.id = id
    }

    private enum CodingKeys: String, CodingKey { case type, id }

    /// 宽松解码：编号可能是数字，也可能是字符串
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = (try? c.decode(String.self, forKey: .type)) ?? "default"
        if let n = try? c.decode(Int.self, forKey: .id) {
            id = n
        } else if let d = try? c.decode(Double.self, forKey: .id) {
            id = Int(exactly: d.rounded())
        } else if let s = try? c.decode(String.self, forKey: .id) {
            id = Int(s)
        } else {
            id = nil
        }
    }

    /// 和网页版一样：自己的照片只写 type，默认头像带编号
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(type, forKey: .type)
        if !isCustom { try c.encode(presetID, forKey: .id) }
    }
}

/// 账户设置（网页版 settings.json）。familyExpanded 是网页版家庭卡的展开状态：iOS 没有这张卡，读到什么原样写回去
struct ProfileSettings: Codable, Equatable {
    var avatar: ProfileAvatar
    var networkSpeed: Int
    var trafficExpanded: Bool
    var familyExpanded: Bool

    /// 服务器上还没有这份设置时（网页版同一组默认值）
    static let defaults = ProfileSettings(avatar: .standard, networkSpeed: 80, trafficExpanded: true, familyExpanded: true)

    init(avatar: ProfileAvatar, networkSpeed: Int, trafficExpanded: Bool, familyExpanded: Bool) {
        self.avatar = avatar
        self.networkSpeed = networkSpeed
        self.trafficExpanded = trafficExpanded
        self.familyExpanded = familyExpanded
    }

    /// 宽松解码：缺的项用默认值，网络速度夹在 0…100
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        avatar = (try? c.decode(ProfileAvatar.self, forKey: .avatar)) ?? .standard
        if let n = try? c.decode(Double.self, forKey: .networkSpeed), n.isFinite {
            networkSpeed = Int(max(0, min(100, n.rounded())))
        } else {
            networkSpeed = 80
        }
        trafficExpanded = (try? c.decode(Bool.self, forKey: .trafficExpanded)) ?? true
        familyExpanded = (try? c.decode(Bool.self, forKey: .familyExpanded)) ?? true
    }
}

// MARK: - 接口

enum ProfileAPI {
    /// 上传的照片最大 5 MB（和后端一致）
    static let maxUpload = 5 * 1024 * 1024

    // MARK: 头像图

    /// 默认头像（演示数据用本地画的图，不连网）
    static func presetURL(_ id: Int) -> URL? {
        let n = (1...7).contains(id) ? id : ProfileAvatar.defaultID
        if DemoData.enabled { return URL(string: "demo://face/\(n)") }
        return SecurityAPI.presetAvatarURL(n)
    }

    /// 自己上传的照片（etag：换了照片就换，图片缓存才会重新取）
    static func customURL(etag: String?) -> URL? {
        guard !DemoData.enabled, let etag, !etag.isEmpty else { return nil }
        return SecurityAPI.ownAvatarURL(etag: etag)
    }

    // MARK: 设置（R2 的 profile 集合）

    /// nil = 没读到（网络错误、内容不对）：留着缓存里的；云端还没有这一份：默认值
    static func settings() async -> ProfileSettings? {
        guard case .success(let doc) = await CloudData.get("profile") else { return nil }
        guard let raw = doc.value else { return .defaults }
        return (try? CloudData.decoder.decode(ProfileSettings.self, from: raw)) ?? .defaults
    }

    /// 存设置（整份以这台为准，直接盖）：成功时返回写下的那一份
    static func saveSettings(_ s: ProfileSettings) async -> (code: Int, settings: ProfileSettings?) {
        guard let raw = try? CloudData.encoder.encode(s) else { return (0, nil) }
        switch await CloudData.put("profile", raw: raw, base: .overwrite) {
        case .saved: return (200, s)
        case .conflict: return (409, nil)
        case .failed(let f): return (f.status, nil)
        }
    }

    /// 上传头像照片（JPEG）：成功回新的 etag
    static func uploadAvatar(jpeg: Data) async -> Result<String, SecurityAPI.Failure> {
        guard jpeg.count <= maxUpload else {
            return .failure(SecurityAPI.Failure(status: 413, code: "too_large", message: L("照片太大。请选择小于 5 MB 的照片。"), attemptsLeft: nil))
        }
        return await SecurityAPI.uploadAvatar(jpeg, type: "image/jpeg")
    }

    // MARK: 验证码（已登录）：换电子邮件发到新地址；验明身份发到自己的邮箱

    private static func reply(_ r: Result<SecurityAPI.OK, SecurityAPI.Failure>) -> SecurityAPI.CodeReply {
        switch r {
        case .success: return .sent
        case .failure(let f): return SecurityAPI.CodeReply(f)
        }
    }

    static func sendEmailCode(_ email: String) async -> SecurityAPI.CodeReply {
        reply(await SecurityAPI.sendMyCode(purpose: "email", email: email))
    }

    /// 核对换电子邮件的验证码：对了就换好，回新的账户
    static func verifyEmailCode(_ code: String) async -> (SecurityAPI.CodeReply, SecurityAPI.User?) {
        switch await SecurityAPI.verifyMyCode(purpose: "email", code: code) {
        case .success(let u): return (.sent, u)
        case .failure(let f): return (SecurityAPI.CodeReply(f), nil)
        }
    }

    static func sendIdentityCode() async -> SecurityAPI.CodeReply {
        reply(await SecurityAPI.sendMyCode(purpose: "verify"))
    }

    static func verifyIdentityCode(_ code: String) async -> SecurityAPI.CodeReply {
        switch await SecurityAPI.verifyMyCode(purpose: "verify", code: code) {
        case .success: return .sent
        case .failure(let f): return SecurityAPI.CodeReply(f)
        }
    }

    // MARK: 姓名

    enum RenameResult { case ok(SecurityAPI.User), failed(String?) }

    /// 改姓名（只是显示的名字，登录名是电子邮件；可以重名）
    static func rename(to: String) async -> RenameResult {
        switch await SecurityAPI.rename(to) {
        case .success(let u): return .ok(u)
        case .failure(let f): return .failed(f.isNetwork ? nil : f.message)
        }
    }
}

// MARK: - 身份验证（更改姓名 / 重设登录面容前）

enum IdentityCheck {
    /// 本机的面容 ID / 触控 ID（网页版用的是本机通行密钥，iOS 直接用系统的生物识别）
    @MainActor
    static func biometric(reason: String) async -> BiometricOutcome {
        let ctx = LAContext()
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err) else { return .unavailable }
        do {
            let ok = try await ctx.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason)
            return ok ? .ok : .failed
        } catch let e as LAError {
            switch e.code {
            case .userCancel, .appCancel, .systemCancel, .userFallback: return .cancelled
            case .authenticationFailed: return .failed
            default: return .unavailable
            }
        } catch {
            return .unavailable
        }
    }
}

// MARK: - 账户资料（头像、设置、电子邮件）

/// 本机缓存（30 天，按账户编号）：打开账户页、启动时先用它上屏，后台再拉
private struct ProfileCache: Codable {
    var owner: String
    var settings: ProfileSettings
    var email: String?
    /// 用户名也存在本机（用户 2026-12-18：打开个人资料先闪一下「未设置」，等服务器回来才变成 @用户名）。
    /// usernameKnown：这份缓存记着用户名的情况（设了 / 没设）；更早的缓存没有这两项，读出来是 nil = 还不知道
    var username: String?
    var usernameKnown: Bool?
    var at: Date
}

@MainActor
@Observable
final class ProfileStore {
    /// 全 App 一份：主页右上的头像（AccountStore.refreshAvatar）和账户页读的是同一份
    static let shared = ProfileStore()

    private static let cacheKey = "cuven_profile_cache_v2"
    private static let cacheTTL: TimeInterval = 30 * 86400

    /// 绑定的账户（账户编号；空 = 没登录）
    private(set) var owner = ""
    private(set) var settings = ProfileSettings.defaults
    /// 自己的照片在 R2 里的 etag（登录状态里带着；没有 = 没传过）
    private(set) var avatarTag: String?
    /// 电子邮件（服务器为准）；nil = 还不知道
    private(set) var email: String?
    /// 唯一的用户名（好友 @ 它邀请你一起看）；还没设 / 还没拉到是 nil
    private(set) var username: String?
    /// 知道用户名的情况了（本机缓存或服务器给过）：之前界面上不说「未设置」，免得先闪一下错的
    private(set) var usernameKnown = false
    /// 第一次拿到资料（缓存或服务器）之前是 false：个人资料卡显示骨架
    private(set) var loaded = false
    /// settings 是真拿到的（缓存或服务器），不是默认值：没拿到之前不往回写，免得把云端的头像盖成默认的
    private(set) var known = false

    @ObservationIgnored private var settingsTask: Task<Bool, Never>?
    @ObservationIgnored private var settingsAt: Date?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var saveGeneration = 0
    @ObservationIgnored private var syncedSpeed: Int?
    @ObservationIgnored private var syncedTraffic: Bool?

    /// 演示数据、没登录：只在本机，不连网
    var syncEnabled: Bool { !DemoData.enabled && !owner.isEmpty }

    /// 现在的头像图：自己的照片（有 etag 才有）或默认头像
    var avatarURL: URL? {
        let a = settings.avatar
        guard a.isCustom else { return ProfileAPI.presetURL(a.presetID) }
        guard syncEnabled, let url = ProfileAPI.customURL(etag: avatarTag) else { return ProfileAPI.presetURL(ProfileAvatar.defaultID) }
        return url
    }

    /// 真拿到过设置时的头像（启动时缓存先上屏用；没拿到过是 nil，不先闪一张默认头像）
    var knownAvatarURL: URL? { known ? avatarURL : nil }

    /// 本机那两个共用设置现在的值
    var localSpeed: Int { min(100, max(0, (UserDefaults.standard.object(forKey: ProfileKeys.networkSpeed) as? Int) ?? 80)) }
    var localTraffic: Bool { (UserDefaults.standard.object(forKey: ProfileKeys.trafficExpanded) as? Bool) ?? true }

    // MARK: 绑定账户、载入

    /// 换了账户（或第一次）：清掉上一位的，读这一位的本机缓存
    func bind(_ key: String, avatarTag tag: String? = nil) {
        if key == owner {
            if tag != avatarTag { avatarTag = tag }
            return
        }
        saveTask?.cancel()
        saveTask = nil
        settingsTask = nil
        settingsAt = nil
        syncedSpeed = nil
        syncedTraffic = nil
        owner = key
        avatarTag = tag
        settings = .defaults
        email = nil
        username = nil
        usernameKnown = false
        known = false
        loaded = false
        guard syncEnabled else {
            // 演示数据 / 没登录：本地占位，不出骨架
            loaded = true
            return
        }
        if let c = readCache(key) {
            settings = c.settings
            email = c.email
            // 用户名先用本机记着的（马上就有，不等服务器）；服务器回来再核对
            if c.usernameKnown == true {
                username = c.username
                usernameKnown = true
            }
            known = true
            loaded = true
        }
    }

    /// 打开账户页：设置和账户（电子邮件、姓名、照片）一起拉
    func load(for key: String, sessionEmail: String) async {
        bind(key, avatarTag: avatarTag)
        guard syncEnabled else {
            loaded = true
            return
        }
        let settingsFetch = Task { await self.refreshSettings(for: key) }
        await refreshAccount(for: key, fallback: sessionEmail)
        _ = await settingsFetch.value
        if owner == key { loaded = true }
    }

    /// 拉设置（同时来的几处只发一次；15 秒内拉过就不再拉）。成功返回 true
    @discardableResult
    func refreshSettings(for key: String) async -> Bool {
        guard syncEnabled, key == owner else { return false }
        if let running = settingsTask { return await running.value }
        if let at = settingsAt, Date().timeIntervalSince(at) < 15 { return true }
        let task = Task<Bool, Never> { [weak self] in
            guard let fetched = await ProfileAPI.settings() else { return false }
            guard let self, self.owner == key else { return false }
            self.applyServer(fetched)
            return true
        }
        settingsTask = task
        let ok = await task.value
        if owner == key {
            settingsTask = nil
            if ok { settingsAt = Date() }
        }
        return ok
    }

    /// 别的设备刚改过网络速度（CloudNudge）：马上再拉一次，不看刚才拉过没有
    func nudged() {
        settingsAt = nil
        Task { await refreshSettings(for: owner) }
    }

    /// 云端的设置为准；本机还有没存上去的改动（防抖中）时，那两个共用设置不盖
    private func applyServer(_ s: ProfileSettings) {
        settings = s
        known = true
        if saveTask == nil {
            syncedSpeed = s.networkSpeed
            syncedTraffic = s.trafficExpanded
            if localSpeed != s.networkSpeed { UserDefaults.standard.set(s.networkSpeed, forKey: ProfileKeys.networkSpeed) }
            if localTraffic != s.trafficExpanded { UserDefaults.standard.set(s.trafficExpanded, forKey: ProfileKeys.trafficExpanded) }
        }
        writeCache()
    }

    /// 账户本身（电子邮件、姓名、照片）：后端为准，登录状态跟着换
    private func refreshAccount(for key: String, fallback: String) async {
        let r = await SecurityAPI.me()
        guard owner == key else { return }
        switch r {
        case .success(let u):
            email = u.email
            username = u.username
            usernameKnown = true
            avatarTag = u.avatar
            writeCache()
            AccountStore.refreshed(u)
            PlayerDiagnostics.applyAccess(u.diagnostics == true)
        case .failure:
            if email == nil, !fallback.isEmpty { email = fallback }
        }
    }

    // MARK: 存设置

    /// 那两个共用设置变了（网络速度滑块、流量概览展开）：0.8 秒内不再变才存
    func scheduleSave() {
        guard syncEnabled else { return }
        saveTask?.cancel()
        saveGeneration += 1
        let generation = saveGeneration
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled, let self else { return }
            await self.flushSettings()
            if self.saveGeneration == generation { self.saveTask = nil }
        }
    }

    private func flushSettings() async {
        let key = owner
        guard syncEnabled else { return }
        // 还没拿到过云端的设置：先拉一次，拿不到就不写（不然头像会被写成默认的）
        if !known { await refreshSettings(for: key) }
        guard known, owner == key else { return }
        guard localSpeed != syncedSpeed || localTraffic != syncedTraffic else { return }
        let body = outgoing(avatar: settings.avatar)
        let (_, saved) = await ProfileAPI.saveSettings(body)
        guard let saved, owner == key else { return }
        // 算在播放设置里：别的设备正放着影片的，等关了播放器再换
        CloudNudge.shared.tell("playback")
        settings = saved
        syncedSpeed = body.networkSpeed
        syncedTraffic = body.trafficExpanded
        settingsAt = Date()
        writeCache()
    }

    /// 发出去的设置：头像 + 本机的两个共用设置 + 读到的家庭卡状态（四项都带上）
    private func outgoing(avatar: ProfileAvatar) -> ProfileSettings {
        ProfileSettings(avatar: avatar, networkSpeed: localSpeed, trafficExpanded: localTraffic,
                        familyExpanded: settings.familyExpanded)
    }

    // MARK: 头像

    enum AvatarChoice { case preset(Int), photo(Data) }

    /// 存头像：照片先上传，再写设置。返回出错的说明，nil = 成功。
    /// 演示数据 / 没登录：只在本机生效（自己的照片存不了，退回默认头像）
    func saveAvatar(_ choice: AvatarChoice) async -> String? {
        let key = owner
        guard syncEnabled else {
            if case .preset(let id) = choice { settings.avatar = .preset(id) } else { settings.avatar = .standard }
            return nil
        }
        let avatar: ProfileAvatar
        var tag = avatarTag
        switch choice {
        case .preset(let id):
            avatar = .preset(id)
        case .photo(let jpeg):
            switch await ProfileAPI.uploadAvatar(jpeg: jpeg) {
            case .success(let etag):
                tag = etag
            case .failure(let f):
                return f.isNetwork ? L("未接入互联网。请检查网络连接后重试。") : (f.code == "too_large" ? L("照片太大。请选择小于 5 MB 的照片。") : L("无法上传照片。请重试。"))
            }
            avatar = .custom
        }
        let body = outgoing(avatar: avatar)
        let (code, saved) = await ProfileAPI.saveSettings(body)
        guard let saved else { return code == 0 ? L("未接入互联网。请检查网络连接后重试。") : L("无法保存设置。请重试。") }
        guard owner == key else { return nil }
        settings = saved
        avatarTag = tag
        AccountStore.avatarTagChanged(tag)
        known = true
        syncedSpeed = body.networkSpeed
        syncedTraffic = body.trafficExpanded
        settingsAt = Date()
        writeCache()
        return nil
    }

    // MARK: 电子邮件、退出

    func applyEmail(_ e: String) {
        email = e.trimmingCharacters(in: .whitespaces)
        writeCache()
    }

    /// 退出登录：资料缓存一起清掉
    func reset() {
        saveTask?.cancel()
        saveTask = nil
        settingsTask = nil
        settingsAt = nil
        syncedSpeed = nil
        syncedTraffic = nil
        owner = ""
        settings = .defaults
        avatarTag = nil
        email = nil
        username = nil
        usernameKnown = false
        known = false
        loaded = false
        UserDefaults.standard.removeObject(forKey: Self.cacheKey)
    }

    /// 用户名改好了（个人资料里的「用户名」）：本机缓存一起更新，下次打开马上就是新的
    func usernameSaved(_ u: String?) {
        username = u
        usernameKnown = true
        writeCache()
    }

    // MARK: 缓存

    private func readCache(_ key: String) -> ProfileCache? {
        guard let d = UserDefaults.standard.data(forKey: Self.cacheKey),
              let c = try? JSONDecoder().decode(ProfileCache.self, from: d),
              c.owner == key, Date().timeIntervalSince(c.at) < Self.cacheTTL else { return nil }
        return c
    }

    private func writeCache() {
        guard syncEnabled, known else { return }
        let c = ProfileCache(owner: owner, settings: settings, email: email,
                             username: username, usernameKnown: usernameKnown ? true : nil, at: Date())
        if let d = try? JSONEncoder().encode(c) { UserDefaults.standard.set(d, forKey: Self.cacheKey) }
    }

    // MARK: 校验

    nonisolated static func isEmail(_ s: String) -> Bool {
        s.range(of: "^[^\\s@]+@[^\\s@]+\\.[^\\s@]+$", options: .regularExpression) != nil
    }

    /// 姓名：中日文、字母、数字、空格及 . - _，1–64 个字（网页版 NAME_RE；JS 的 \w 只是 ASCII，这里照写）
    nonisolated static func isValidName(_ s: String) -> Bool {
        s.range(of: "^[A-Za-z0-9_\\u4E00-\\u9FFF\\u3040-\\u30FF. \\-]{1,64}$", options: .regularExpression) != nil
    }
}
