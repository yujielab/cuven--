import SwiftUI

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

/// 分集那一排的最后一张：还没播的下一集。和前面的卡一样大，画面压得很暗，点不动（DSMediaCard 的字和边距）
struct NextAirCard: View {
    let next: NextAir
    let art: URL?
    let tall: Bool
    let metrics: DSMetrics

    var body: some View {
        let w = tall ? metrics.episodeTallCardWidth : metrics.wideCardWidth
        let h = tall ? (w / 1.3).rounded() : (w * 9 / 16).rounded()
        let pad: CGFloat = metrics.wide ? 18 : 14
        let shape = RoundedRectangle(cornerRadius: DSRadius.card(tall ? w * 1.4 : w), style: .continuous)
        let date = next.day.formatted(.dateTime.month(.wide).day().locale(L10n.locale))
        ZStack(alignment: .bottomLeading) {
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
        .background(DSFill.placeholder)
        .clipShape(shape)
        .overlay(shape.strokeBorder(DSFill.hairline, lineWidth: 1))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("episode-next-air")
    }
}
