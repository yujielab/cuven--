import SwiftUI
import UIKit

/// 这一季还在播、已经播出的都有了：下一集是第几集、哪天播
struct NextAir: Equatable {
    var episode: Int
    var day: Date

    /// 只看分集页本来就取到的（TMDB 这一季的每一集和播出日期）。手上最后一集的后面那一集还没播才有：
    /// 已经播了、只是还没有的不说（不告诉人缺哪几集）；日期不知道的、三个月以外的（多半会改）也不说
    static func after(_ files: [EpisodeFile], _ info: [Int: SeasonEpisode], now: Date = Date()) -> NextAir? {
        // 没写集号的（按日期播的），编的号和 TMDB 的对不上
        guard !files.isEmpty, !files.contains(where: { $0.ep == nil || $0.label != nil }), let have = files.compactMap({ $0.last ?? $0.ep }).max(),
              let ep = info[have + 1], let day = noon(ep.airDate) else { return nil }
        let cal = Calendar.current, today = cal.startOfDay(for: now)
        guard day >= today, let limit = cal.date(byAdding: .month, value: 3, to: today), day <= limit else { return nil }
        return NextAir(episode: have + 1, day: day)
    }

    /// 只有日子、没有钟点：当成这里的那一天，不按时区挪。正午：哪个时区都不会写成前后一天
    private static func noon(_ s: String?) -> Date? {
        let p = (s ?? "").prefix(10).split(separator: "-").compactMap { Int($0) }
        guard p.count == 3, p[0] > 1900 else { return nil }
        var c = Calendar(identifier: .gregorian)
        c.timeZone = Calendar.current.timeZone
        return c.date(from: DateComponents(year: p[0], month: p[1], day: p[2], hour: 12))
    }
}

/// 分集那一排的最后一张：还没播的下一集。和前面的卡一样大，画面压得很暗（DSMediaCard 的字和边距）。
/// 已经看到手上最后一集的，右上多一颗铃铛：点一下打开「新片和新剧集通知」；没看到那儿的点了也不会提醒，不给
struct NextAirCard: View {
    let next: NextAir
    let art: URL?
    let tall: Bool
    let metrics: DSMetrics
    /// 手上的这几集，和它们是哪一季的：看到哪儿了只在这张卡里读，不带着整页重算
    let files: [EpisodeFile]
    let season: String
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(NewTitles.key) private var wanted = false
    /// 系统设置里 Cuven 的通知是关着的
    @State private var blocked = false
    @State private var asking = false

    init(next: NextAir, art: URL?, tall: Bool, metrics: DSMetrics, files: [EpisodeFile], season: String) {
        self.next = next
        self.art = art
        self.tall = tall
        self.metrics = metrics
        self.files = files
        self.season = season
    }

    var body: some View {
        let near = model.playback.latest(files, of: season)?.index == files.count - 1, on = wanted && !blocked
        let date = next.day.formatted(.dateTime.month(.wide).day().locale(L10n.locale))
        Button(action: turnOn) { card(date, bell: near ? (on ? "bell.fill" : "bell") : nil) }
            .buttonStyle(PressableStyle())
            .allowsHitTesting(near && !on)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L("第 \(next.episode) 集") + " · " + L("\(date)播出"))
            .accessibilityValue(near && on ? L("到时会通知你") : "")
            .accessibilityHint(near && !on ? L("打开新剧集通知") : "")
            .accessibilityAddTraits(near && !on ? .isButton : [])
            .accessibilityAction { if near, !on { turnOn() } }
            .accessibilityIdentifier("episode-next-air")
            // 看一眼系统里关没关，从系统设置回来再看一次；这里不弹询问
            .task(id: scenePhase) { blocked = await NewTitles.blocked() }
    }

    /// 系统还没问过的这时才问；以前拒绝过的直接去系统设置
    private func turnOn() {
        guard !asking else { return }
        asking = true
        Task { @MainActor in
            let refused = await NewTitles.blocked()
            wanted = true
            blocked = await NewTitles.ask()
            asking = false
            if refused, let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
            if !blocked { Haptics.success() }
        }
    }

    private func card(_ date: String, bell: String?) -> some View {
        let w = tall ? metrics.episodeTallCardWidth : metrics.wideCardWidth
        let h = tall ? (w / 1.3).rounded() : (w * 9 / 16).rounded()
        let pad: CGFloat = metrics.wide ? 18 : 14
        let shape = RoundedRectangle(cornerRadius: DSRadius.card(tall ? w * 1.4 : w), style: .continuous)
        return ZStack(alignment: .bottomLeading) {
            DSParallaxArt(url: art, metrics: metrics, size: CGSize(width: w, height: h), effect: tall ? .bottomBlurTall : .bottomBlur)
                .opacity(0.35)
            VStack(alignment: .leading, spacing: 2) {
                Text(L("第 \(next.episode) 集"))
                    .font(.headline)
                    .foregroundStyle(DSInk.secondary)
                    .lineLimit(1)
                Text(L("\(date)播出"))
                    .font(.subheadline)
                    .foregroundStyle(DSInk.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .dynamicTypeSize(...(tall ? DynamicTypeSize.large : DynamicTypeSize.xLarge))
            .padding(.horizontal, pad)
            .padding(.bottom, pad - 2)
        }
        .frame(width: w, height: h)
        .overlay(alignment: .topTrailing) {
            if let bell {
                Image(systemName: bell)
                    .font(.headline)
                    .foregroundStyle(.white)
                    .contentTransition(.symbolEffect(.replace))
                    .animation(DSMotion.fade, value: bell)
                    .padding(pad)
            }
        }
        .background(DSFill.placeholder)
        .clipShape(shape)
        .overlay(shape.strokeBorder(DSFill.hairline, lineWidth: 1))
    }
}
