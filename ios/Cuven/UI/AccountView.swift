import SwiftUI
import UIKit
import UserNotifications

// MARK: - 账户与设置（主页右上的头像点开）

/// 圆形头像：账户设置里的头像（默认头像或自己上传的），存在本机（AvatarCache），第一帧就是它。
/// 用户要求「预先在设备上缓存头像，仅在确认没有头像时才回退成默认头像兜底，不要使用首字母」：
/// 还不知道是哪张（第一次登录还没拉到、断网且本机没有）只画一个空的圆，不写首字母；默认头像要服务器确认没有才用（见 AvatarCache）
/// 账户页滚过头部以后顶上那一截（用户要求「这个位置换成头像 + 名字」「顶部导航栏用渐进式模糊，不允许有硬边界线」）：
/// 底是渐进式模糊（DSProgressiveBar：头像取的主色压在磨砂上，从上往下淡掉、多淡出 36 点，没有底线），
/// 左边 30 点的圆头像 + 名字，和下面卡片的左边对齐，竖着在导航栏那一行里。不接点按（底下照样能滚、能点）
struct AccountTopBar: View {
    let name: String
    /// 导航栏那一截的高（滚动区顶部的安全区）
    let height: CGFloat
    let leading: CGFloat
    let tint: Color

    var body: some View {
        let bar = max(52, height)
        HStack(spacing: 10) {
            AvatarView(size: 30)
            Text(name)
                .font(.headline)
                .foregroundStyle(.white)
                .lineLimit(1)
        }
        .frame(height: 44)
        // 和下面那一列卡同一个宽、同一个左边（那一列最宽 680、居中；都在安全区里排）
        .padding(.horizontal, leading)
        .frame(maxWidth: 680, alignment: .leading)
        .frame(maxWidth: .infinity)
        // 和系统标题同一行：贴着导航栏那一截的下沿（上面那点是弹层顶边留的空）
        .padding(.top, bar - 44)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .frame(maxWidth: .infinity, alignment: .top)
        .background(alignment: .top) {
            // 底铺满整张弹层的宽：iPhone Duo「侧边一列」的形态，右边那一列（系统时间、信号、关闭钮，约 84 点的安全区）
            // 底下也是同一块渐进式模糊。以前只铺到安全区边上，那一列露出没压过的底色，顶上一条竖着的硬边（用户截图圈出来的）
            DSProgressiveBar(tint: tint, tintOpacity: 0.55, solid: bar / (bar + 36))
                .frame(height: bar + 36)
                .ignoresSafeArea(edges: .horizontal)
        }
        .allowsHitTesting(false)
    }
}

/// 账户页头部滚出去了多少点（0 = 原位，封顶 160）。单独一个可观察的小对象：
/// 每滚一点只有头部那两小块（AccountHeaderFade）重画，整页的 body 不跟着重算
@MainActor @Observable
final class AccountHeaderScroll {
    var offset: CGFloat = 0
    /// 头部滚出去了：名字接到导航栏里。卡顿：以前是账户页的 @State，滚过 150 点那一下整页二十几行一起重算；
    /// 放在这里，只有顶上那一截（AccountTopBarSlot）读它
    var showName = false
}

/// 顶上那一截出没出：单独一个小视图读 showName，滚过头部那一下只重画它
private struct AccountTopBarSlot: View {
    let scroll: AccountHeaderScroll
    let name: String
    let height: CGFloat
    let leading: CGFloat
    let tint: Color

    var body: some View {
        if scroll.showName {
            AccountTopBar(name: name, height: height, leading: leading, tint: tint)
                .ignoresSafeArea(edges: .top)
                .transition(.opacity)
        }
    }
}

/// 账户页那个滚动视图上挂的两件事：滚过头部以后顶上换成「头像 + 名字」；记下头部滚出去了多少
private struct AccountScrollTracking: ViewModifier {
    let header: AccountHeaderScroll
    /// 头部往下让了多少（AccountView.headerLift）：名字滚出去的那一下跟着往后挪
    var lift: CGFloat = 0

    func body(content: Content) -> some View {
        let lift = lift
        return content
            // 头部（头像 88 + 16 + 名字）约 150 点高：名字滚出去了才接到导航栏里（以前还有一颗胶囊，是 200）
            .onScrollGeometryChange(for: Bool.self) { g in
                g.contentOffset.y + g.contentInsets.top > 150 + lift
            } action: { _, v in
                withAnimation(.easeOut(duration: 0.2)) { header.showName = v }
            }
            // 取整、封顶：滚过头部以后这个数不再变，不白白重画
            .onScrollGeometryChange(for: CGFloat.self) { g in
                let d = g.contentOffset.y + g.contentInsets.top
                return min(160 + lift, max(0, d.rounded()))
            } action: { _, v in
                header.offset = v
            }
    }
}

/// 头部的一块（头像、名字）：滚到导航栏那一截底下时跟着淡出去（滚过 from 点开始、to 点淡完），滚回来原样淡回来。
/// 这一页顶上不画系统的滚动边缘，以前头像和名字清清楚楚地从系统时间、关闭钮底下穿过去，到 150 点才被顶上那一截盖住。
/// 只改透明度、不位移，「减弱动态效果」时也一样
private struct AccountHeaderFade<Content: View>: View {
    let scroll: AccountHeaderScroll
    let from: CGFloat
    let to: CGFloat
    @ViewBuilder var content: () -> Content

    var body: some View {
        let t = min(1, max(0, (scroll.offset - from) / max(1, to - from)))
        // 先合成一层再淡：头像的影子不会从半透明的头像里透出来
        content()
            .compositingGroup()
            .opacity(1 - Double(t))
    }
}

struct AvatarView: View {
    @Environment(AccountStore.self) private var account
    var size: CGFloat = 34

    var body: some View {
        let img = AvatarCache.shared.avatar(for: account.session?.key)
        ZStack {
            Circle().fill(Color.white.opacity(0.12))
            if let img {
                Image(uiImage: img)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
                    .transition(.opacity)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(Circle().strokeBorder(.white.opacity(0.22), lineWidth: 0.5))
        .task(id: account.session?.key) { await account.refreshAvatar() }
    }
}

/// 查看头像（用户要求 2026-12-18「改成查看头像按钮」）：黑底上一张大头像（整张照片，不裁成圆，圆角方块），
/// 关掉的按钮在头像下面：液态玻璃胶囊「返回个人设置」（用户要求「按钮放置位置改成头像下方 改成(返回个人设置)」，
/// 以前是右上角的 ×）；点一下空白、往下拉也能关
struct AvatarViewer: View {
    @Environment(AccountStore.self) private var account
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 往下拉了多少（拉过 120 点、或者甩下去就关）
    @State private var pull: CGFloat = 0

    var body: some View {
        GeometryReader { geo in
            // 头像下面留出按钮（48）和间距（28），四周再留 20
            let side = min(600, geo.size.width - 40, geo.size.height - 40 - 76)
            ZStack {
                Color.black.ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { dismiss() }
                VStack(spacing: 28) {
                    if let img = AvatarCache.shared.avatar(for: account.session?.key) {
                        Image(uiImage: img)
                            .resizable()
                            .interpolation(.high)
                            .scaledToFit()
                            .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                            .frame(maxWidth: max(0, side), maxHeight: max(0, side))
                            .accessibilityLabel(L("头像"))
                            .accessibilityAddTraits(.isImage)
                    }
                    Button { dismiss() } label: {
                        Text(L("返回个人设置"))
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 24)
                            .frame(minHeight: 48)
                            .glassEffect(.regular.interactive(), in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("avatar-viewer-back")
                }
                .offset(y: pull)
                .gesture(
                    DragGesture(minimumDistance: 12)
                        .onChanged { v in pull = max(0, v.translation.height) }
                        .onEnded { v in
                            if v.translation.height > 120 || v.predictedEndTranslation.height > 260 {
                                dismiss()
                            } else {
                                withAnimation(reduceMotion ? .easeOut(duration: 0.2) : .snappy) { pull = 0 }
                            }
                        }
                )
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .background(Color.black)
        .environment(\.colorScheme, .dark)
    }
}

/// 账户与设置：标签栏的「我的」（用户要求照 Netflix，头像是导航的最后一格；以前是主页右上的头像点开的弹层）。照用户给的参考图（Apple「游戏」App 的个人页）重做：
/// · 底：从头像取主色（取不到用紫色）往下渐暗到深灰，顶上那一截是这个颜色；
/// · 头部居中：88 点的圆头像（点它整屏看大头像）、大号粗体的名字；
/// · 头部下面是个人资料卡（账户页移植（网页版）：头像、姓名、电子邮件、登录面容，见 AccountProfile.swift；「订阅」那一行用户要求移除），
///   顶替以前那颗「个人档案」胶囊钮和它推进去的那一页（那一页的「登录方式」「登录时间」挪到「登录与安全」）；
/// · 下面每一组是一行粗体的组名 + 一张圆角 26 的半透明卡，卡里一行一项：左边一枚灰色符号，标题 + 一行灰色说明，右边「›」、开关或数值；
/// · 往上滚过头部，名字接到导航栏里；当弹层用时右上是系统的关闭钮（iOS 26 的玻璃圆钮），当标签页时没有。
/// 内容：个人资料卡、网络、使用洞察（含「清除缓存」）、观看（第一项是「Cuven Smart Library」，含「小组件」一页、新片和新剧集通知；「清除继续观看」在「继续观看」那一页里）、播放、语言（界面语言、首选音轨、首选字幕）、兼容性（只有旧机型有）、反馈（报告问题、晃动开关）、登录与安全（「片库」「关于」「存储」三组用户要求移除 / 并走），最底下单独一张「退出登录」（先用系统的确认：C44、C47；文案照网页版）。
/// 「新片和新剧集通知」打开的那一刻才向系统要权限（C78、C79）；系统里关着就多一行「打开设置」（C97）。
struct AccountView: View {
    /// 是标签栏「我的」那一页（不是弹层）：没有关闭钮
    var inTab = false
    @Environment(AppModel.self) private var model
    @Environment(AccountStore.self) private var account
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(PlayerCoordinator.autoplayKey) private var autoplayNext = true
    /// 自动跳过片头（PlayerSkip）：没开过的是关着
    @AppStorage(PlayerSkip.autoKey) private var autoSkipIntro = false
    /// 网速撑不住原画时放小一点的（ExternalEase）：没动过的是开着
    @AppStorage(ExternalEase.key) private var autoEase = true
    /// 流畅插帧（Core/FrameInterpolation.swift）：关闭 / 自研引擎 / 仅系统插帧；诊断小字；HDR 实验项
    @AppStorage(FrameInterpolation.key) private var interpolationMode = FrameInterpolation.Mode.off.rawValue
    @AppStorage(FrameInterpolation.diagnosticsKey) private var interpolationDiagnostics = FrameInterpolation.Diagnostics.off.rawValue
    @AppStorage(FrameInterpolation.hdrKey) private var interpolationHDR = false
    @AppStorage(FrameInterpolation.neuralKey) private var interpolationNeural = true
    /// 播放器诊断（Core/PlayerDiagnostics.swift）：关闭 / 基本 / 基本 + 画面帧检测
    @AppStorage(PlayerDiagnostics.key) private var playerDiagnostics = PlayerDiagnostics.Level.off.rawValue
    /// 诊断（插帧诊断、播放器诊断）只给控制台里指定的账户（用户要求 2026-12-18「给所有人移除诊断入口只给指定人开放」）
    @AppStorage(PlayerDiagnostics.allowedKey) private var diagnosticsAllowed = false
    /// 改进兼容性的档位：关闭 / 标准 / 增强（Compat.swift）。没选过的时候按机型（旧机型开）；这一组只有旧机型有
    @State private var compatLevel = Compat.level
    /// 影院光影（半折播放器：画面里的光映在控制卡片上）的模式，这一行显示当前是哪一种
    /// 首选音轨 / 首选字幕（用户要求，TrackPrefs.swift）
    @AppStorage(TrackPrefs.audioKey) private var audioPref = TrackPrefs.Audio.auto.rawValue
    @AppStorage(TrackPrefs.subtitleKey) private var subtitlePref = TrackPrefs.Subtitle.auto.rawValue
    /// 「新片和新剧集通知」：自己选的开 / 关。系统那边的通知权限另看（notifyBlocked）
    @AppStorage(AccountView.notifyKey) private var notifyWanted = false
    /// 和账户设置同步的两个本机设置（网络速度、流量概览展开；「使用」那两张卡改它们）：一变就防抖存回账户
    @AppStorage(ProfileKeys.networkSpeed) private var networkSpeed = 80
    @AppStorage(ProfileKeys.trafficExpanded) private var trafficExpanded = true
    /// 个人资料卡、头部头像打开的弹层（头像、电子邮件、更改姓名、重设登录面容）
    @State private var profileSheet: ProfileSheet?
    /// 查看头像（点头部的头像）：整屏看大头像
    @State private var viewingAvatar = false
    /// 在线字幕服务的状态（「语言」里「首选字幕」下面那一行）：每次打开账户页问一次（后端缓存 10 分钟）
    @State private var subsProbe = SubsStatusProbe()
    /// 顶上导航栏那一截有多高（滚动区顶部的安全区）：滚过头部以后「头像 + 名字」那一行放在这一截里
    @State private var navTop: CGFloat = 56
    /// 系统设置里 Cuven 的通知是关着的（拒绝过，或者后来到设置里关了）
    @State private var notifyBlocked = false
    @State private var notifyAsking = false
    @State private var confirmSignOut = false
    /// 「晃动 iPhone 报告问题」（Core/Feedback.swift）
    @AppStorage(FeedbackCenter.shakeKey) private var shakeFeedback = true
    /// 智能添加按钮（详情页的「+」，DetailArcMenu.swift）：iPhone Duo 折起时一直用，那时「界面」这一组不出现
    @AppStorage(SmartAddButton.key) private var smartAdd = false
    @Environment(\.duoColumn) private var duoColumn
    /// 顶上那一截的颜色：头像的主色（取不到是紫色）
    @State private var tint = AccountPalette.fallback

    static let notifyKey = NewTitles.key
    @Environment(\.horizontalSizeClass) private var hsc
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 头部滚出去了多少：只有头部那两小块读它（AccountHeaderFade），整页不跟着每一帧重算
    @State private var headerScroll = AccountHeaderScroll()

    /// 显式写出来：结构里有 private 的存储属性，自动生成的逐成员构造器在别的文件里用不了
    init(inTab: Bool = false) {
        self.inTab = inTab
    }

    private var displayName: String { account.displayName.isEmpty ? L("访客") : account.displayName }

    var body: some View {
        ZoomStack {
            ScrollView {
                VStack(spacing: 0) {
                    header
                    // 组与组之间 34 → 窄屏 44、宽屏 52（用户要求「保持一定的留白，整个界面看上去不会拥挤」）：
                    // 以前一张卡的底和下一个组名只隔 34，组名读着像贴在上一张卡下面
                    VStack(alignment: .leading, spacing: hsc == .compact ? 44 : 52) {
                        // 个人资料卡（账户页移植（网页版）：网页版账户页的第一张卡）；签名最后 48 小时上面多一张
                        VStack(alignment: .leading, spacing: 18) {
                            signatureNotice
                            ProfileCard { profileSheet = $0 }
                        }
                        // 网络（网页版的第二张卡：45 根竖条的滑块，在 iOS 上管正片缓冲多少秒，AccountUsage.swift）；
                        // Cuven Pass Pro（影片经加速节点传输，AccountPassPro.swift）并在这张卡里（用户要求）
                        NetworkSpeedCard()
                        // 使用洞察 · 流量概览（网页版的第三张卡；数是这台设备真的下载了多少，不是网页版的随机数）
                        UsageInsightsCard()
                        // 通知并进了「观看」那一组（用户要求）
                        watchingGroup
                        playbackGroup
                        // 智能添加按钮（用户要求 2026-12-19：iPhone Duo 以外的机型也能在设置里预览、打开）
                        if !duoColumn { interfaceGroup }
                        // 界面语言（用户要求 2026-12-21「允许APP内切换语言」）：iPhone Duo 折起时也有
                        languageGroup
                        // 兼容性（用户要求 2026-12-21「自动识别机型 仅旧机型显示」）：只有旧机型（Compat.legacyDevice）有这一组
                        if Compat.legacyDevice { compatGroup }
                        // 反馈（用户要求的晃动反馈：不晃也能从这里报告问题，晃动开关也在这里）
                        feedbackGroup
                        securityGroup
                        // 退出登录那张卡，底下一行版本（用户要求 2026-12-21「Cuven Max Private Assets (版本号)」）
                        VStack(spacing: 18) {
                            signOutGroup
                            versionFooter
                        }
                    }
                    // 名字下面直接是个人资料卡（没有组名），比以前到第一个组名（40）近一点
                    .padding(.top, 28)
                }
                // 卡更宽一点（用户要求卡片更精致）：窄屏（iPhone、折起的 Duo）左右 24 → 16 点，和系统分组列表一样；宽屏照旧 24
                .padding(.horizontal, hsc == .compact ? 16 : 24)
                // 页底多留一点（44 → 56，和别的页的 pageBottom 差不多）：最后一组不贴着屏底的标签栏
                .padding(.bottom, 56)
                .frame(maxWidth: 680)
                .frame(maxWidth: .infinity)
            }
            .scrollIndicators(.hidden)
            .background { AccountBackdrop(tint: tint).ignoresSafeArea() }
            // 系统导航栏底下的滚动边缘不画（不要「硬」的那种实色底 + 硬边，用户截图）：顶上那一截由下面的 AccountTopBar 自己画渐进式模糊
            .scrollEdgeEffectHidden(true, for: .top)
            .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { navTop = $0 }
            // 标题不交给系统：滚过头部以后顶上是「头像 + 名字」（AccountTopBar，用户要求），系统那一行只留关闭钮
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                // 系统的关闭（iOS 26 是右上一颗玻璃圆钮里的「×」：C14、C53）；标签页没有
                if !inTab {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(role: .close) { dismiss() }
                            .accessibilityIdentifier("account-done")
                    }
                }
            }
            // 名字滚出去了才接到导航栏里；头部跟着滚动淡出去（两件事都在 AccountScrollTracking 里）
            .modifier(AccountScrollTracking(header: headerScroll, lift: headerLift))
            // 顶上那一截：滚过头部以后，渐进式模糊的底 + 左边「头像 + 名字」（用户要求：以前这里只有名字，底下是一块实色、一条硬边）
            .overlay(alignment: .top) {
                AccountTopBarSlot(scroll: headerScroll, name: displayName, height: navTop,
                                  leading: hsc == .compact ? 16 : 24, tint: tint)
            }
            .sheet(item: $profileSheet) { ProfileSheetView(sheet: $0) }
            // 不用 zoom 转场：它给头像套了一层方的容器，头像的软影落在方块上，头像四周出现一圈方形的暗影（用户截图）
            .fullScreenCover(isPresented: $viewingAvatar) { AvatarViewer() }
            // 网络速度、流量概览展开改了：0.8 秒内不再变就存回账户设置（服务器读回来写进本机时也会走到这里，值没变不发请求）
            .onChange(of: networkSpeed) { _, _ in ProfileStore.shared.scheduleSave() }
            .onChange(of: trafficExpanded) { _, _ in ProfileStore.shared.scheduleSave() }
            .task {
                seedNotifyPreference()
                await refreshNotify()
                // 离上次「获取软件更新」超过一天：悄悄取一次（加速节点表、兼容性组件）
                await RuntimeUpdate.shared.checkIfStale()
            }
            // 账户资料（设置、电子邮件）：每次打开都刷新，缓存先上屏（网页版每次进账户屏都刷新）
            .task(id: account.session?.key) {
                guard let s = account.session else { return }
                await ProfileStore.shared.load(for: s.key, sessionEmail: s.email)
            }
            .task(id: AvatarCache.shared.version) { loadTint() }
            .onChange(of: scenePhase) { _, phase in
                // 从系统设置回来：通知权限可能变了
                if phase == .active { Task { @MainActor in await refreshNotify() } }
            }
        }
        .environment(\.colorScheme, .dark)
    }

    // MARK: 头部

    /// 头像（点它整屏看大头像；还没有头像照片时打开头像选择）、名字。
    /// 以前名字下面还有一颗「个人档案」胶囊钮，推进去看用户名、电子邮件、登录方式与时间：
    /// 现在由下面的个人资料卡顶替（登录方式、登录时间挪到「登录与安全」）
    private var header: some View {
        VStack(spacing: 0) {
            // 头像、名字各自滚到导航栏那一截底下时淡出去（头像占 6–94 点、名字 110–151 点）；
            // 名字淡完正好接上顶上的「头像 + 名字」（滚过 150 点出现）
            AccountHeaderFade(scroll: headerScroll, from: 8 + headerLift, to: 90 + headerLift) { headerAvatar }
            AccountHeaderFade(scroll: headerScroll, from: 104 + headerLift, to: 150 + headerLift) { headerName }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 6 + headerLift)
    }

    /// 头部往下让多少：iPhone Duo「侧边一列」的形态里顶上没有安全区（状态栏在侧边那一列里），头像以前离屏幕顶只有 6 点、贴着顶边；
    /// 用户要求（真机截图）头像顶落在离屏幕顶约 58 点。顶上有导航栏那一截的（普通 iPhone、弹层）照旧
    private var headerLift: CGFloat { max(0, 52 - navTop) }

    private var headerAvatar: some View {
        // 点头像整屏看大头像（用户要求 2026-12-18「移除查看按钮 之后改用点击头像」：以前右下 / 底下有一颗「查看」）；
        // 还没有头像照片时没有可看的，点了打开头像选择。换头像在下面资料卡「头像」那一行
        let hasPhoto = AvatarCache.shared.avatar(for: account.session?.key) != nil
        return Button {
            if hasPhoto {
                Haptics.selection()
                viewingAvatar = true
            } else {
                profileSheet = .avatar
            }
        } label: {
            AvatarView(size: 88)
                // 一团很淡的软影：头像从渐变的底上浮起来一点（头像选择里的大头像也有影子）
                .shadow(color: .black.opacity(0.25), radius: 14, y: 8)
        }
        .buttonStyle(PressableStyle(scale: 0.96))
        .accessibilityLabel(L("头像"))
        .accessibilityHint(hasPhoto ? L("查看大头像") : L("更改头像"))
        .accessibilityIdentifier("account-header-avatar")
    }

    private var headerName: some View {
        Text(displayName)
            .font(.largeTitle.bold())
            .foregroundStyle(.white)
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .padding(.top, 16)
            .accessibilityAddTraits(.isHeader)
    }

    // MARK: 各组

    /// 重签的签名快到期了（SignatureExpiry）：过期以后 App 打不开，所以放在最上面；平时没有这一张
    @ViewBuilder
    private var signatureNotice: some View {
        if let end = SignatureExpiry.soon() {
            AccountCard {
                AccountRow(icon: "exclamationmark.circle", title: L("App 签名即将到期"), subtitle: SignatureExpiry.text(end), subtitleLines: 5) {
                    EmptyView()
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("account-signature")
        }
    }

    /// 观看：点进去是整页清单（在这一页里推进去）。行里不写「共 N 部」（用户要求全局去掉影片计数）
    private var watchingGroup: some View {
        AccountGroup(title: L("观看")) {
            // 用户自己的 WebDAV / Emby / Jellyfin，里面的影片并进片库（用户要求 2026-12-22；ExternalServersView.swift）。放在第一项（用户要求 2026-12-24）
            if !DemoData.enabled {
                NavigationLink {
                    ExternalServersView(tint: tint)
                        .duoHidesTabBar()
                        .dsSoftTopEdge()
                        .blurPopPage()
                } label: {
                    AccountRow(icon: "sparkles.rectangle.stack", title: "Cuven Smart Library", subtitle: "Emby · Jellyfin · Plex · WebDAV · " + L("文件夹")) { AccountChevron() }
                }
                .buttonStyle(AccountRowPress())
                .accessibilityIdentifier("account-servers")
                AccountDivider()
            }
            NavigationLink(value: Route.shelf(.continueWatching)) {
                AccountRow(icon: "play.circle", title: L("继续观看")) { AccountChevron() }
            }
            .buttonStyle(AccountRowPress())
            AccountDivider()
            NavigationLink(value: Route.shelf(.watchlist)) {
                AccountRow(icon: "bookmark", title: L("想看")) { AccountChevron() }
            }
            .buttonStyle(AccountRowPress())
            AccountDivider()
            NavigationLink(value: Route.shelf(.downloads)) {
                AccountRow(icon: "arrow.down.circle", title: L("已下载")) { AccountChevron() }
            }
            .buttonStyle(AccountRowPress())
            .accessibilityIdentifier("account-downloads")
            AccountDivider()
            // 「一起看邀请」那一行按用户要求移除（2026-12-21：一起看的邀请是即时弹窗，不用到这里翻）
            // 小组件页（用户要求专门一页：上方无缝形变的预览、底部小 / 中 / 大滑块；WidgetPreview.swift）
            NavigationLink {
                WidgetStudioView()
                    .dsSoftTopEdge()
                    .blurPopPage()
            } label: {
                AccountRow(icon: "square.grid.2x2", title: L("小组件")) { AccountChevron() }
            }
            .buttonStyle(AccountRowPress())
            .accessibilityIdentifier("account-widgets")
            AccountDivider()
            // 「继续观看」已经在里面（App/CuvenIntents.swift）：能放到主屏幕、设给操作按钮
            Button { if let u = URL(string: "shortcuts://") { openURL(u) } } label: {
                AccountRow(icon: "square.2.stack.3d", title: L("快捷指令")) { AccountChevron() }
            }
            .buttonStyle(AccountRowPress())
            .accessibilityIdentifier("account-shortcuts")
            AccountDivider()
            // 新片上架通知（以前单独一组「通知」，用户要求并进「观看」）
            notifyRows
            // 「清除继续观看」以前是这一组的最后一行，用户要求放到「继续观看」那一项下（2026-12-21）：
            // 现在在「继续观看」那一页的右上角（ShelfView.swift 的 ClearContinueButton）
        }
    }

    /// 新片和新剧集通知：打开开关的那一刻才向系统要通知权限，不在启动时、也不在隐私闸门里问（C78、C79）。
    /// 系统里关着就多一行「打开设置」，直接跳到系统里 Cuven 的通知设置，不描述路径（C97、F89）
    /// 并在「观看」那一组里（用户要求）
    @ViewBuilder
    private var notifyRows: some View {
        AccountRow(icon: "bell", title: L("新片和新剧集通知"),
                   subtitle: notifyWanted && notifyBlocked ? L("通知已在「设置」中关闭") : L("有新影片上架，或你在看的剧有新一集时通知你")) {
            Toggle(L("新片和新剧集通知"), isOn: notifyBinding)
                .labelsHidden()
                .accessibilityHint(L("有新影片上架，或你在看的剧有新一集时通知你"))
                .tint(.green)
                .accessibilityIdentifier("account-notify")
        }
        if notifyWanted && notifyBlocked {
            AccountDivider()
            Button { openNotificationSettings() } label: {
                AccountRow(icon: "gearshape", title: L("打开设置"), subtitle: L("在「设置」中允许 Cuven 发送通知")) { AccountChevron() }
            }
            .buttonStyle(AccountRowPress())
            .accessibilityIdentifier("account-notify-settings")
        }
    }

    /// 播放：自动播放下一集、流畅插帧（和它的几项）、播放器诊断。首选音轨 / 首选字幕挪到「语言」（用户要求 2026-12-21）。
    /// 分隔线放在每一行的前面：后面几行按开关出现，放在后面会在这一组的最后多出一条
    private var playbackGroup: some View {
        let interpolation = FrameInterpolation.Mode(rawValue: interpolationMode) ?? .off
        return AccountGroup(title: L("播放", "settings")) {
            AccountRow(icon: "forward.end", title: L("自动播放下一集"), subtitle: L("一集播完后自动播放下一集")) {
                Toggle(L("自动播放下一集"), isOn: $autoplayNext)
                    .labelsHidden()
                    .accessibilityHint(L("一集播完后自动播放下一集"))
                    .tint(.green)
            }
            // 片头的标记是用户自己的服务器给的，片库的影片没有：没加过这样的服务器，开了也没有用，不列
            if ExternalStore.shared.servers.contains(where: { $0.kind.isMediaServer }) {
                AccountDivider()
                AccountRow(icon: "forward", title: L("自动跳过片头"), subtitle: L("自动跳过片头和前情提要")) {
                    Toggle(L("自动跳过片头"), isOn: $autoSkipIntro)
                        .labelsHidden()
                        .accessibilityHint(L("自动跳过片头和前情提要"))
                        .tint(.green)
                        .accessibilityIdentifier("account-skip-intro")
                }
            }
            AccountDivider()
            AccountRow(icon: "dial.low", title: L("自动降低画质"), subtitle: L("网络较慢时播放较低的画质")) {
                Toggle(L("自动降低画质"), isOn: $autoEase)
                    .labelsHidden()
                    .accessibilityHint(L("网络较慢时播放较低的画质"))
                    .tint(.green)
                    .accessibilityIdentifier("account-auto-ease")
            }
            AccountDivider()
            // 流畅插帧（用户要求「自研管线和思路，最大化利用插帧」；「仅系统插帧」是先做的那一版，留着对比）：整行是一颗系统弹出菜单
            Menu {
                Picker(L("流畅插帧"), selection: $interpolationMode) {
                    ForEach(FrameInterpolation.Mode.allCases) { Text($0.label).tag($0.rawValue) }
                }
            } label: {
                AccountRow(icon: "film.stack", title: L("流畅插帧"), subtitle: interpolation.hint) {
                    AccountMenuValue(interpolation.label)
                }
            }
            .menuStyle(.button)
            .buttonStyle(AccountRowPress())
            .accessibilityLabel(L("流畅插帧"))
            .accessibilityValue(interpolation.label)
            .accessibilityHint(interpolation.hint)
            if interpolation != .off, diagnosticsAllowed {
                AccountDivider()
                Menu {
                    Picker(L("插帧诊断"), selection: $interpolationDiagnostics) {
                        ForEach(FrameInterpolation.Diagnostics.allCases) { Text($0.label).tag($0.rawValue) }
                    }
                } label: {
                    AccountRow(icon: "waveform.path.ecg", title: L("插帧诊断"), subtitle: L("在左上角显示插帧数据")) {
                        AccountMenuValue(interpolationDiagnosticsValue.label)
                    }
                }
                .menuStyle(.button)
                .buttonStyle(AccountRowPress())
                .accessibilityLabel(L("插帧诊断"))
                .accessibilityValue(interpolationDiagnosticsValue.label)
            }
            if interpolation == .motion {
                AccountDivider()
                AccountRow(icon: "brain", title: L("神经关键帧"), subtitle: L("画面复杂时改用系统插帧，过渡更自然；关闭后更省电")) {
                    Toggle(L("神经关键帧"), isOn: $interpolationNeural)
                        .labelsHidden()
                        .accessibilityHint(L("画面复杂时改用系统插帧，过渡更自然；关闭后更省电"))
                        .tint(.green)
                }
                AccountDivider()
                AccountRow(icon: "sun.max", title: L("HDR 也插帧（实验）"), subtitle: L("适用于 HDR10 和 HLG，杜比视界始终原样播放")) {
                    Toggle(L("HDR 也插帧（实验）"), isOn: $interpolationHDR)
                        .labelsHidden()
                        .accessibilityHint(L("适用于 HDR10 和 HLG，杜比视界始终原样播放"))
                        .tint(.green)
                }
            }
            if diagnosticsAllowed {
                AccountDivider()
                playerDiagnosticsRow
            }
            // 「影院光影」「光影实验室」两行按用户要求移除（参数固定，模式在播放器 Touch Bar 的「光效」上换）
        }
        .sensoryFeedback(.selection, trigger: interpolationMode)
        .sensoryFeedback(.selection, trigger: interpolationDiagnostics)
        .sensoryFeedback(.selection, trigger: playerDiagnostics)
    }

    /// 首选音轨 / 首选字幕（用户要求「允许设置字幕和音轨首选项」）：整行是一颗系统弹出菜单，勾着当前那一项（C11）。
    /// 以前在「播放」里，用户要求归到「语言」下（2026-12-21），排在「界面语言」后面
    @ViewBuilder
    private var trackPrefRows: some View {
        let audio = TrackPrefs.Audio(rawValue: audioPref) ?? .auto
        let subtitle = TrackPrefs.Subtitle(rawValue: subtitlePref) ?? .auto
        Menu {
            Picker(L("首选音轨"), selection: Binding(get: { audioPref }, set: { audioPref = $0; TrackPrefs.touch(TrackPrefs.audioKey) })) {
                ForEach(TrackPrefs.Audio.allCases) { Text($0.label).tag($0.rawValue) }
            }
        } label: {
            AccountRow(icon: "waveform", title: L("首选音轨"), subtitle: audio.hint) {
                AccountMenuValue(audio.label)
            }
        }
        .menuStyle(.button)
        .buttonStyle(AccountRowPress())
        .accessibilityLabel(L("首选音轨"))
        .accessibilityValue(audio.label)
        .accessibilityHint(audio.hint)
        AccountDivider()
        Menu {
            Picker(L("首选字幕"), selection: Binding(get: { subtitlePref }, set: { subtitlePref = $0; TrackPrefs.touch(TrackPrefs.subtitleKey) })) {
                ForEach(TrackPrefs.Subtitle.allCases) { Text($0.label).tag($0.rawValue) }
            }
        } label: {
            AccountRow(icon: "captions.bubble", title: L("首选字幕"), subtitle: subtitle.hint) {
                AccountMenuValue(subtitle.label)
            }
        }
        .menuStyle(.button)
        .buttonStyle(AccountRowPress())
        .accessibilityLabel(L("首选字幕"))
        .accessibilityValue(subtitle.label)
        .accessibilityHint(subtitle.hint)
        // 在线字幕服务的状态（用户要求）：正常 / 额度用完 / 账号不对 / 连不上 / 没开启；点一下重新检测（AccountSubsStatus.swift）
        // 只给诊断账户（和「播放器诊断」同一道闸）：这一行不出现，它 .task 里的检测也就不会发出去
        if diagnosticsAllowed {
            AccountDivider()
            SubsStatusRow(probe: subsProbe)
        }
    }

    /// 「界面」：智能添加按钮。上面一块能点的预览（和详情页同一颗「+」），下面是开关
    private var interfaceGroup: some View {
        AccountGroup(title: L("界面")) {
            SmartAddPreview()
            AccountRow(icon: "plus.circle", title: L("智能添加按钮"), subtitle: L("详情页的返回和下载收进一颗「+」，轻点展开、滑动选择")) {
                Toggle(L("智能添加按钮"), isOn: $smartAdd)
                    .labelsHidden()
                    .accessibilityHint(L("详情页的返回和下载收进一颗「+」，轻点展开、滑动选择"))
                    .tint(.green)
                    .accessibilityIdentifier("account-smart-add")
            }
        }
        .sensoryFeedback(.selection, trigger: smartAdd)
    }

    /// 「语言」：界面语言（跟随系统 / 简体中文 / English），下面是首选音轨、首选字幕。整行是一颗系统弹出菜单，和「流畅插帧」那一行一样。
    /// 选了马上换，停在这一页不动（L10n.setChoice：用过 L() 的视图自己重画）；系统自己的界面（播放器的音轨 / 字幕菜单、
    /// 系统弹窗的按钮）下次打开 App 时跟上
    private var languageGroup: some View {
        let choice = L10n.choice
        return AccountGroup(title: L("语言")) {
            Menu {
                Picker(L("界面语言"), selection: Binding(get: { L10n.choice }, set: { L10n.setChoice($0) })) {
                    ForEach(AppLanguage.allCases) { Text($0.title).tag($0) }
                }
            } label: {
                AccountRow(icon: "globe", title: L("界面语言"), subtitle: L("更改后立即生效")) {
                    AccountMenuValue(choice.title)
                }
            }
            .menuStyle(.button)
            .buttonStyle(AccountRowPress())
            .accessibilityLabel(L("界面语言"))
            .accessibilityValue(choice.title)
            .accessibilityIdentifier("account-language")
            AccountDivider()
            // 首选音轨 / 首选字幕（用户要求 2026-12-21 从「播放」归到这里）
            trackPrefRows
        }
        .sensoryFeedback(.selection, trigger: choice)
        .sensoryFeedback(.selection, trigger: audioPref)
        .sensoryFeedback(.selection, trigger: subtitlePref)
    }

    /// 播放器诊断（用户要求「加一个播放器诊断 hud 设置」：画面停在一帧、声音照走时截图反馈；Core/PlayerDiagnostics.swift）：
    /// 整行是一颗系统弹出菜单，和「插帧诊断」一样；选了「画面帧检测」说明换成耗电的提醒
    private var playerDiagnosticsRow: some View {
        let level = PlayerDiagnostics.Level(rawValue: playerDiagnostics) ?? .off
        return Menu {
            Picker(L("播放器诊断"), selection: $playerDiagnostics) {
                ForEach(PlayerDiagnostics.Level.allCases) { Text($0.label).tag($0.rawValue) }
            }
        } label: {
            AccountRow(icon: "stethoscope", title: L("播放器诊断"), subtitle: level.hint) {
                AccountMenuValue(level.label)
            }
        }
        .menuStyle(.button)
        .buttonStyle(AccountRowPress())
        .accessibilityLabel(L("播放器诊断"))
        .accessibilityValue(level.label)
        .accessibilityHint(level.hint)
    }

    private var interpolationDiagnosticsValue: FrameInterpolation.Diagnostics {
        FrameInterpolation.Diagnostics(rawValue: interpolationDiagnostics) ?? .off
    }

    /// 改进兼容性（用户要求：iPad（第 9 代）和更早的机型放不了）。说明照实写：改的是片源的规格标记，画面数据不变。
    /// 只在旧机型上出现（上面 body 里按 Compat.legacyDevice 认机型）；别的机型不用选，放不了时播放器自己升档（Player.swift）
    private var compatGroup: some View {
        AccountGroup(title: L("兼容性")) {
            AccountRow(icon: "ipad.landscape", title: L("改进兼容性"),
                       subtitle: compatLevel == .enhanced ? L("适用于无法播放 4K、HDR 或杜比视界的设备和显示器") : L("适用于 iPad（第 9 代）及更早机型")) {
                Picker(L("改进兼容性"), selection: $compatLevel) {
                    ForEach(Compat.Level.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .tint(.white.opacity(0.7))
                .accessibilityIdentifier("account-compat")
            }
            AccountDivider()
            // 获取软件更新（用户要求）：热更新兼容性组件（改标记时用的上限）
            RuntimeUpdateRow(scope: .compat)
        }
        .onChange(of: compatLevel) { _, l in Compat.level = l }
        .sensoryFeedback(.selection, trigger: compatLevel)
    }

    // 「片库」（片子数量、刷新片库）和「关于」（版本、片源、账户服务）两组用户要求移除；片库照常在主页下拉刷新


    /// 登录方式、登录的设备，下面是面容 ID / 触控 ID 快速登录的开关（用户要求放在「登录的设备」下面）；
    /// 「登录方式」以前在「个人档案」那一页，那一页由个人资料卡顶替后挪到这里
    @ViewBuilder
    private var securityGroup: some View {
        if let s = account.session {
            AccountGroup(title: L("登录与安全")) {
                // 「登录时间」「扫描登录其他设备」两行按用户要求移除（扫描在主页头像旁边的「光学扫描」圆钮）
                AccountRow(icon: "key", title: L("登录方式")) { AccountValue(Self.methodName(s.method, bio: account.biometryName)) }
                // 新后端一台设备一条登录：看有哪些、登出不认识的（新设备登录的提醒邮件让用户来这里）
                if s.method != "demo" {
                    AccountDivider()
                    Button { profileSheet = .devices } label: {
                        AccountRow(icon: "laptopcomputer.and.iphone", title: L("登录的设备"), subtitle: L("查看并管理已登录的设备")) { AccountChevron() }
                    }
                    .buttonStyle(AccountRowPress())
                    .accessibilityIdentifier("account-devices")
                }
                // 用面容 ID / 触控 ID 登录：以前是这一组的第一行，用户要求挪到「登录的设备」下面（2026-12-21）
                if account.loginRequired && account.biometryAvailable {
                    AccountDivider()
                    AccountRow(icon: account.biometrySymbol, title: L("使用\(account.biometryName) 登录"), subtitle: L("下次轻点一下即可登录")) {
                        Toggle(L("使用\(account.biometryName) 登录"), isOn: faceIDBinding)
                            .labelsHidden()
                            .accessibilityHint(L("下次轻点一下即可登录"))
                            .tint(.green)
                    }
                }
                AccountDivider()
                Button { profileSheet = .terms } label: {
                    AccountRow(icon: "doc.text", title: L("服务协议")) { AccountChevron() }
                }
                .buttonStyle(AccountRowPress())
                .accessibilityIdentifier("account-terms")
                AccountDivider()
                Button { profileSheet = .privacy } label: {
                    AccountRow(icon: "hand.raised", title: L("隐私说明")) { AccountChevron() }
                }
                .buttonStyle(AccountRowPress())
                .accessibilityIdentifier("account-privacy")
            }
        }
    }

    /// 反馈：「报告问题」打开和晃动一样的那一页（截下当前页面），下面晃动的开关
    private var feedbackGroup: some View {
        AccountGroup(title: L("反馈")) {
            Button {
                FeedbackCenter.shared.open()
            } label: {
                AccountRow(icon: "exclamationmark.bubble", title: L("报告问题"), subtitle: L("附上当前页面的截图和诊断信息")) { AccountChevron() }
            }
            .buttonStyle(AccountRowPress())
            .accessibilityIdentifier("account-report-problem")
            AccountDivider()
            AccountRow(icon: "iphone.radiowaves.left.and.right", title: L("晃动报告问题"), subtitle: L("在任意页面晃动设备即可报告问题")) {
                Toggle(L("晃动报告问题"), isOn: $shakeFeedback)
                    .labelsHidden()
                    .accessibilityHint(L("在任意页面晃动设备即可报告问题"))
                    .tint(.green)
            }
        }
    }

    /// 退出登录单独一张卡、红字居中，点了先用系统的确认（C44、C47）
    @ViewBuilder
    private var signOutGroup: some View {
        if account.loginRequired {
            AccountCard {
                Button { confirmSignOut = true } label: {
                    Text(L("退出登录"))
                        .font(.body.weight(.semibold))
                        // 系统深色下的红（以前偏粉的 #FF6B61：设计复查）
                        .foregroundStyle(Color(red: 1.0, green: 0.27, blue: 0.23))
                        .frame(maxWidth: .infinity, minHeight: 54)
                        .contentShape(Rectangle())
                }
                .buttonStyle(AccountRowPress())
                .accessibilityIdentifier("account-signout")
                // 文案照网页版的退出确认（logout-sheet）；仍是系统的确认（C44、C47）。
                // 挂在这颗钮上：iOS 26 起确认框是从来源弹出来的气泡，以前挂在整页上，箭头指到「登录的设备」那一行（用户截图）
                .confirmationDialog(L("要退出登录吗？"), isPresented: $confirmSignOut, titleVisibility: .visible) {
                    Button(L("退出登录"), role: .destructive) {
                        dismiss()
                        // 登录层淡入（网页版鉴权层打开：0.28 秒 --silk-in）
                        withAnimation(.timingCurve(0.22, 0.68, 0.28, 1, duration: 0.28)) { account.signOut() }
                    }
                    Button(L("取消"), role: .cancel) {}
                } message: {
                    Text(L("退出后，下次使用需要重新登录。"))
                }
            }
        }
    }

    /// 页底一行：Cuven Max Private Assets（版本号）（用户要求 2026-12-21）。能长按选中拷贝（报告问题时对得上是哪一版）
    private var versionFooter: some View {
        let info = Bundle.main.infoDictionary
        let v = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        let b = info?["CFBundleVersion"] as? String ?? "1"
        return Text(verbatim: "Cuven Max Private Assets (\(v).\(b))")
            .font(.footnote)
            .foregroundStyle(DSInk.tertiary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .textSelection(.enabled)
            .accessibilityIdentifier("account-version")
    }

    static func methodName(_ m: String, bio: String) -> String {
        switch m {
        case "password": return L("密码")
        case "otp", "email_otp": return L("电子邮件验证码")
        case "reset": return L("重设密码")
        case "faceid": return bio
        case "register": return L("新建账户")
        case "pair": return L("光学配对")
        case "demo": return L("演示")
        // 不认得的方式不把服务端的代码原样给人看（2026-12-19 发行前文案整理）；空的就不写
        case "": return ""
        default: return L("其他方式")
        }
    }

    /// 顶上那一截的颜色：取头像的平均色（只用色相，饱和度、亮度压到参考图那样）；头像就是本机存的那一张，不再下载
    private func loadTint() {
        guard let cg = AvatarCache.shared.avatar(for: account.session?.key)?.cgImage,
              let c = ImageEffects.averageColor(cg, bottom: 1) else { return }
        withAnimation(.easeInOut(duration: 0.6)) { tint = AccountPalette.tint(from: c) }
    }

    // MARK: 通知

    private var notifyBinding: Binding<Bool> {
        Binding(
            get: { notifyWanted },
            set: { on in
                // 系统里关着通知时，「打开设置」那一行跟着开关淡入 / 收走，卡不一下子跳高
                withAnimation(DSMotion.adapt(DSMotion.snap, reduce: reduceMotion)) { notifyWanted = on }
                if on { askNotify() }
            })
    }

    /// 打开开关时：系统还没问过就弹系统的询问；问过了就只看结果（拒绝过的只能到设置里开）
    private func askNotify() {
        guard !notifyAsking else { return }
        notifyAsking = true
        Task { @MainActor in
            setNotifyBlocked(await NewTitles.ask())
            notifyAsking = false
        }
    }

    /// 看一眼系统里的通知权限（打开这一页时、从系统设置回来时）
    private func refreshNotify() async {
        setNotifyBlocked(await NewTitles.blocked())
    }

    /// 系统里的通知权限变了：「打开设置」那一行淡入 / 收走，整页一起动（没变就什么都不做）
    private func setNotifyBlocked(_ blocked: Bool) {
        guard blocked != notifyBlocked else { return }
        withAnimation(DSMotion.adapt(DSMotion.snap, reduce: reduceMotion)) { notifyBlocked = blocked }
    }

    /// 以前在隐私闸门里开过通知的人：这里的开关一开始就是开着（只在还没有这项设置时看一次）
    private func seedNotifyPreference() {
        guard UserDefaults.standard.object(forKey: Self.notifyKey) == nil,
              let raw = UserDefaults.standard.string(forKey: PrivacyGate.key)?.data(using: .utf8),
              let r = try? JSONDecoder().decode(PrivacyGate.Record.self, from: raw) else { return }
        notifyWanted = r.scopes.notifications
    }

    /// 直接打开系统设置里 Cuven 的通知那一页（C97）
    private func openNotificationSettings() {
        guard let url = URL(string: UIApplication.openNotificationSettingsURLString) else { return }
        openURL(url)
    }

    // MARK: 登录

    private var faceIDBinding: Binding<Bool> {
        Binding(
            get: { account.faceIDUser != nil && account.faceIDUser == account.session?.email },
            set: { on in
                guard on else { account.disableFaceID(); return }
                // 开了给一下成功触感；验证没通过给一下错误触感（开关自己弹回关）；自己取消的不震
                Task {
                    switch await account.enableFaceID() {
                    case .ok: Haptics.success()
                    case .failed: Haptics.error()
                    default: break
                    }
                }
            })
    }

}

// 以前这里是「个人档案」那一页（头部胶囊钮推进去：用户名、电子邮件、登录方式、登录时间）。
// 账户页移植（网页版）后由头部下面的个人资料卡顶替（AccountProfile.swift），登录方式与时间挪到「登录与安全」。

// MARK: - 部件（参考图：Apple「游戏」App 的个人页）

/// 一组：粗体组名 + 一张卡（+ 卡下一行灰色说明）
/// 组名 + 一张卡。卡下面不再放说明文字（用户要求移除这类解释性文本）
struct AccountGroup<Rows: View>: View {
    let title: String
    @ViewBuilder var rows: () -> Rows
    /// 在这里读尺寸类别：各处（账户页、网络、使用洞察）调用时不用多传一个参数
    @Environment(\.horizontalSizeClass) private var hsc

    var body: some View {
        // 组名到卡 14 → 窄屏 18、宽屏 22：和别的页标题到一张卡（blockTitleGap）一样远，组名不挤着卡
        VStack(alignment: .leading, spacing: hsc == .compact ? 18 : 22) {
            Text(title)
                .font(.dsSectionTitle)
                .foregroundStyle(.white)
                .padding(.leading, 2)
                .accessibilityAddTraits(.isHeader)
            AccountCard(content: rows)
        }
    }
}

/// 圆角 24 的半透明卡：一层 7% 的白、一圈白的细边（行矮了以后圆角跟着收一点：26 → 24）。
/// 细边上亮下暗（14% → 6%，以前一圈都是 9%）：像一片玻璃的上沿接着光，卡从底上分出来，下沿不抢眼
struct AccountCard<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        let edge = LinearGradient(colors: [Color.white.opacity(0.14), Color.white.opacity(0.06)], startPoint: .top, endPoint: .bottom)
        VStack(spacing: 0) { content() }
            .background(shape.fill(Color.white.opacity(0.07)))
            .clipShape(shape)
            .overlay(shape.strokeBorder(edge, lineWidth: 1))
    }
}

/// 卡里一行的几个距离（设计轮 2（并行·library））：行的左右内边距、符号那一列的宽、符号到字的间距。
/// 细线和卡下的说明都按它们对齐，不再各写各的数
enum AccountMetrics {
    /// 卡边到符号（也是卡下说明的左边线）
    static let inset: CGFloat = 20
    /// 符号那一列（默认字号时；跟着动态字体放大）。用户要求卡片更精致：40 → 32
    static let iconColumn: CGFloat = 32
    /// 符号到字（16 → 14）
    static let gap: CGFloat = 14
}

/// 卡里的一行：左边一枚灰色符号，标题 + 一行灰色说明，右边「›」、开关或数值。
/// 符号和它那一列跟着动态字体放大（@ScaledMetric：以前写死 24 点，字放大了符号还是那么小：F23、F71）；
/// 标题放不下时折成两行，不截断（F24）
struct AccountRow<Trailing: View>: View {
    let icon: String
    let title: String
    var subtitle: String? = nil
    var titleColor: Color = .white
    /// 说明最多几行；电子邮件、姓名这种一个值的写 1（放不下从中间省略，不在地址中间折行：用户截图）
    var subtitleLines: Int = 2
    var subtitleTruncation: Text.TruncationMode = .tail
    @ViewBuilder var trailing: () -> Trailing
    @ScaledMetric(relativeTo: .title3) private var iconSize: CGFloat = 21
    @ScaledMetric(relativeTo: .title3) private var iconColumn: CGFloat = AccountMetrics.iconColumn
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        // 辅助功能大字号：右边的开关、数值、「›」挪到字下面，标题和说明占满一行，不被挤成一字一行（HIG Typography）
        if typeSize.isAccessibilitySize {
            HStack(alignment: .top, spacing: AccountMetrics.gap) {
                iconView
                VStack(alignment: .leading, spacing: 8) {
                    texts
                    trailing()
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, AccountMetrics.inset)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        } else {
            regular
        }
    }

    private var iconView: some View {
        Image(systemName: icon)
            .font(.system(size: iconSize, weight: .regular))
            .foregroundStyle(DSInk.secondary)
            .frame(width: iconColumn)
            .accessibilityHidden(true)
    }

    private var texts: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.body.weight(.semibold))
                .foregroundStyle(titleColor)
            if let subtitle {
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(DSInk.tertiary)
                    .truncationMode(subtitleTruncation)
            }
        }
    }

    private var regular: some View {
        // 用户要求个人信息页的卡片「在视觉上优雅精致」：标题 Title 3 → Body 半粗（20 → 17 点）、说明 Callout → Subheadline，
        // 符号 24 → 21、符号列 40 → 32、间距 16 → 14，一行 66 / 78 → 54 / 64 点高——
        // 字那一列宽出 16 点，折起的 Duo 上邮箱、「用于登录的面容数据」不再折成两行，整张卡矮了约四分之一
        HStack(spacing: AccountMetrics.gap) {
            Image(systemName: icon)
                .font(.system(size: iconSize, weight: .regular))
                // 符号比下面的说明（0.55）亮一级、比标题暗一级：三级分得开（以前 0.6，和说明差不多：设计复查）
                .foregroundStyle(DSInk.secondary)
                .frame(width: iconColumn)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(titleColor)
                    .lineLimit(2)
                if let subtitle {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(DSInk.tertiary)
                        .lineLimit(subtitleLines)
                        .truncationMode(subtitleTruncation)
                }
            }
            Spacer(minLength: 12)
            trailing()
        }
        .padding(.horizontal, AccountMetrics.inset)
        .padding(.vertical, 10)
        .frame(minHeight: subtitle == nil ? 54 : 64)
        .contentShape(Rectangle())
    }
}

/// 两行之间的细线：从字的左边线起头、一直到卡的右边（设计轮 2（并行·library）：以前从卡边往里 16 点起头，
/// 比符号还靠左 4 点；系统分组列表的分隔线都从字那一列开始：F2、C30）
struct AccountDivider: View {
    @ScaledMetric(relativeTo: .title3) private var iconColumn: CGFloat = AccountMetrics.iconColumn

    var body: some View {
        Rectangle()
            .fill(Color.white.opacity(0.1))
            .frame(height: 0.5)
            .padding(.leading, AccountMetrics.inset + iconColumn + AccountMetrics.gap)
    }
}

/// 行尾的「›」：和系统列表的一样小（Footnote 半粗，跟着动态字体走），和「首选音轨」那种上下箭头一个大小。
/// 以前写死 17 点，和标题一样大，比旁边的上下箭头粗一圈。符号用 chevron.forward（和请求中心的行尾同一个：设计复查）
struct AccountChevron: View {
    var body: some View {
        Image(systemName: "chevron.forward")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(DSInk.tertiary)
            .accessibilityHidden(true)
    }
}

/// 行尾的灰字数值
struct AccountValue: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.callout)
            // 缓存大小这种会变的数：等宽数字，清掉以后不跳宽窄
            .monospacedDigit()
            .foregroundStyle(DSInk.tertiary)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
    }
}

/// 行尾的弹出菜单：当前选的那一项 + 上下箭头（系统弹出按钮的样子）
struct AccountMenuValue: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        HStack(spacing: 5) {
            AccountValue(text)
            Image(systemName: "chevron.up.chevron.down")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(DSInk.tertiary)
                .accessibilityHidden(true)
        }
    }
}

/// 整行可点的按下效果：底上一层淡白
struct AccountRowPress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        AccountRowPressBody(configuration: configuration)
    }
}

/// iPad 接了触控板 / 鼠标：指针停在一行上，这一行铺一层更淡的白（系统分组列表的悬停高亮），移开淡掉；
/// 被卡的圆角裁着，第一行、最后一行不露直角。iPhone 停不上指针，不挂观察
private struct AccountRowPressBody: View {
    let configuration: ButtonStyleConfiguration
    @State private var hovering = false

    var body: some View {
        let fill = configuration.isPressed ? 0.07 : (hovering ? 0.04 : 0)
        let label = configuration.label
            .background(Color.white.opacity(fill))
            .animation(.easeOut(duration: 0.15), value: fill)
        if UIDevice.current.userInterfaceIdiom == .phone {
            label
        } else {
            label.onHover { hovering = $0 }
        }
    }
}

/// 整页的底：顶上是头像的主色，往下渐暗到深灰（参考图：紫 → 深紫 → 灰）
struct AccountBackdrop: View {
    let tint: Color

    var body: some View {
        ZStack {
            Color(white: 0.09)
            LinearGradient(stops: [
                .init(color: tint, location: 0),
                .init(color: tint.opacity(0.45), location: 0.28),
                .init(color: Color.black.opacity(0.0), location: 0.62),
            ], startPoint: .top, endPoint: .bottom)
            // 中段压暗一点，卡里的白字读得清
            LinearGradient(stops: [
                .init(color: .black.opacity(0), location: 0.1),
                .init(color: .black.opacity(0.45), location: 0.42),
                .init(color: .black.opacity(0), location: 0.78),
            ], startPoint: .top, endPoint: .bottom)
            Seal(down: (0...8).map { shade(Double($0) / 8) }).allowsHitTesting(false)
        }
        .accessibilityHidden(true)
    }

    /// 上面几层叠起来，从上往下到这一处是什么颜色（版权字样照着它调墨）
    private func shade(_ y: Double) -> Color {
        let color = y < 0.28 ? 1 - 0.55 * y / 0.28 : max(0, 0.45 * (0.62 - y) / 0.34)
        let dark = y < 0.42 ? max(0, 0.45 * (y - 0.1) / 0.32) : max(0, 0.45 * (0.78 - y) / 0.36)
        return Color(white: 0.09).mix(with: tint, by: color, in: .device).mix(with: .black, by: dark, in: .device)
    }
}

/// 头像取色：保留色相，饱和度和亮度落到参考图那种「带一点颜色的深紫」；太灰（几乎没颜色）的头像用默认紫
enum AccountPalette {
    static let fallback = Color(hue: 0.70, saturation: 0.55, brightness: 0.52)

    static func tint(from c: UIColor) -> Color {
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard c.getHue(&h, saturation: &s, brightness: &b, alpha: &a), s > 0.12 else { return fallback }
        return Color(hue: Double(h), saturation: Double(min(0.7, max(0.38, s))), brightness: 0.5)
    }
}
