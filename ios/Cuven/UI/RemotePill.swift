import SwiftUI

// 遥控的弹层收起来以后，自己的那台还放着：屏幕顶上留一颗小胶囊——小海报 + 「正在「iPad」上播放」，点了直接回到遥控器。
// 摆在哪、什么样子和下载弹窗收小时一样（DownloadPill.swift 的 DownloadPillLayer 摆它），两样都有时先放这一颗。
// 它什么时候在、隔多久问一句，规矩在 DeviceLink.session；电视上的 Emby、Jellyfin 没有这一颗（要不停地问那台服务器）。
// 往上一划收走；这台自己放着片子（画中画也算）时不出

struct RemotePillView: View {
    let session: DeviceLink.Session
    @Environment(AppModel.self) private var model
    /// 往上拖了多少（松手、被系统打断都自己弹回去）
    @GestureState(resetTransaction: Transaction(animation: .snappy(duration: 0.3))) private var pull: CGFloat = 0
    /// 刚划过：松手那一下不当成点
    @State private var swipedAt = Date.distantPast

    var body: some View {
        let film = session.film, word = session.word
        let poster = word.path.flatMap { model.remotePoster($0, series: word.series) } ?? model.remotePoster(film.path, series: film.series)
        Button { open() } label: {
            HStack(spacing: 8) {
                if let poster {
                    DSThumb(url: poster, width: 20)
                } else {
                    Image(systemName: "ipad.and.iphone")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(DSInk.secondary)
                }
                Text(status)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .padding(.leading, 12)
            .padding(.trailing, 16)
            .frame(height: 44)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .clipShape(Capsule())
        .background {
            Capsule()
                .fill(DuoNavInk.body)
                .padding(3.5)
                .blur(radius: 2)
                .allowsHitTesting(false)
        }
        .overlay {
            Capsule()
                .strokeBorder(DuoNavInk.rim, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .glassEffect(.clear.interactive(), in: Capsule())
        .offset(y: pull)
        .simultaneousGesture(swipe)
        // 高是定的：大字号封顶
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(status)
        .accessibilityValue(model.displayTitle(path: word.path ?? film.path, seriesPath: word.path == nil ? film.series : word.series, fallback: film.title))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { open() }
        .accessibilityActions {
            Button(L("隐藏")) { DeviceLink.shared.leave() }
        }
        .accessibilityIdentifier("remote-pill")
    }

    private var status: String {
        switch session.word.on {
        case .paused: return L("已暂停")
        case .starting: return L("正在「\(session.name)」上打开…")
        default: return L("正在「\(session.name)」上播放")
        }
    }

    private func open() {
        guard Date().timeIntervalSince(swipedAt) >= 0.35 else { return }
        Haptics.light()
        ExternalRemoteHost.show(session)
    }

    private var swipe: some Gesture {
        DragGesture(minimumDistance: 8)
            .updating($pull) { v, state, _ in
                // 往上跟手，往下只让出一点点
                let y = v.translation.height
                state = y < 0 ? y : min(12, y * 0.2)
            }
            .onChanged { _ in swipedAt = Date() }
            .onEnded { v in
                swipedAt = Date()
                guard v.translation.height < -20 || v.predictedEndTranslation.height < -64 else { return }
                Haptics.light()
                DeviceLink.shared.leave()
            }
    }
}
