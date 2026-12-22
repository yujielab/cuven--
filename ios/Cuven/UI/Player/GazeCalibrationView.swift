import SwiftUI
import UIKit

// MARK: - 视线校准（7 点）
//
// 用户要求「允许使用前校准眼睛 类似iphone眼动追踪」（当时画了 7 个点），2026-12-17「直接完整的增强追踪」：
// 头别动，眼睛依次看屏幕上 7 个白点（正中、四个角、左右两边）。每个点先等 0.7 秒（眼睛跳过去、停稳），再收 1 秒的样本
// （眨眼的帧不要；不够就多等一会儿，还不够就这个点再来一次）。拟合好（GazeCalibration.swift）马上进视线测试：一个光点跟着你看的地方走，
// 对不上可以重来。按追踪方式、摄像头、界面方向各存一份（HeadTracker.saveGaze），换了方向要再校准一次。
// 追踪停着的时候（没给相机权限、设备过热、摄像头被收回）直接写明为什么：以前只转圈写「请正对前置摄像头…」，怎么等都开始不了
// （用户反馈 2026-12-23，iPhone 13 Pro Max「无法校准视线」：那台一直很热，摄像头给关了）。
// 画面铺满整个屏幕（不让安全区）：点的位置和视差那一页的画面是同一套 0…1 坐标。

struct GazeCalibrationView: View {
    let onClose: () -> Void

    private enum Step: Equatable {
        case intro
        case point(Int)
        case test(Double)
        case failed(String)
    }

    /// 7 个点（0…1，左上为原点）：正中、四个角、左右两边；离边留一圈（iPhone Duo 屏下摄像头那块、圆角都让开）
    static let targets: [CGPoint] = [
        CGPoint(x: 0.5, y: 0.5),
        CGPoint(x: 0.1, y: 0.14), CGPoint(x: 0.9, y: 0.14),
        CGPoint(x: 0.1, y: 0.86), CGPoint(x: 0.9, y: 0.86),
        CGPoint(x: 0.1, y: 0.5), CGPoint(x: 0.9, y: 0.5),
    ]

    /// 一个点至少要这么多帧
    private static let enough = 8

    @State private var step: Step = .intro
    @State private var run: Task<Void, Never>?
    /// 正在收这个点的样本（白点外圈跟着走一圈，告诉用户「在记了，再盯一会儿」）
    @State private var sampling = false
    /// 视线测试里最近一次认到眼睛的时刻（只在画的时候读写，不触发重画）
    @State private var gazeSeen = GazeSeenBox()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let tracker = HeadTracker.shared

    var body: some View {
        ZStack {
            // 点和测试光点：整块屏幕的坐标
            GeometryReader { proxy in
                let size = proxy.size
                ZStack {
                    Color.black
                    if case .point(let i) = step {
                        target
                            .position(x: Self.targets[i].x * size.width, y: Self.targets[i].y * size.height)
                            .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.6)))
                            .id(i)
                    }
                    if case .test = step {
                        TimelineView(.animation) { timeline in
                            if let g = tracker.gazeNow() {
                                let _ = gazeSeen.mark(timeline.date)
                                Circle()
                                    .fill(.white.opacity(0.9))
                                    .frame(width: 22, height: 22)
                                    .shadow(color: .white.opacity(0.8), radius: 14)
                                    .position(x: g.x * size.width, y: g.y * size.height)
                            } else if timeline.date.timeIntervalSince(gazeSeen.last) > 0.8 {
                                // 好一会儿没认到眼睛（眨眼那几帧不算）：光点不见了，说一声为什么（不然像是坏了）
                                Text(L("未检测到眼睛。请正对屏幕。"))
                                    .font(.footnote.weight(.medium))
                                    .foregroundStyle(.white.opacity(0.6))
                                    .position(x: size.width / 2, y: size.height * 0.2)
                                    .allowsHitTesting(false)
                            }
                        }
                    }
                }
            }
            .ignoresSafeArea()
            // 字和按钮：让开安全区和 iPhone Duo 摄像头那一块（和视差那一页的控件一样，CameraClearance）
            GeometryReader { proxy in
                let cam = CameraClearance.insets(in: proxy)
                VStack(spacing: 14) {
                    HStack {
                        // 整颗胶囊都能点（以前边距在按钮外面，只有字能点）
                        Button { close() } label: {
                            Text(L("取消"))
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 16)
                                .frame(minHeight: 44)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.white)
                        .glassEffect(.regular.interactive(), in: Capsule())
                        Spacer()
                    }
                    Spacer()
                    panel
                        .animation(.easeInOut(duration: 0.2), value: tracker.status)
                    Spacer()
                }
                .padding(.top, cam.top)
                .padding(.bottom, cam.bottom)
                .padding(.leading, cam.leading)
                .padding(.trailing, cam.trailing)
                .padding(.horizontal, 24)
                .padding(.vertical, 16)
                .frame(width: proxy.size.width, height: proxy.size.height)
            }
        }
        // 字跟着「更大字体」变大，最大到辅助功能第 2 档（再大白点那几步的提示和按钮就挤不下了）
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .onDisappear {
            run?.cancel()
            tracker.gazeSink = nil
        }
    }

    /// 要看的那个点：白芯 + 一圈。收样本的那 1 秒外圈亮着走一圈（减弱动态效果时只是整圈亮起来）
    private var target: some View {
        ZStack {
            Circle()
                .stroke(.white.opacity(0.3), lineWidth: 2)
                .frame(width: 40, height: 40)
            Circle()
                .trim(from: 0, to: sampling || reduceMotion ? 1 : 0)
                .stroke(.white, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .frame(width: 40, height: 40)
                .opacity(sampling ? 1 : 0)
                .animation(sampling ? (reduceMotion ? .easeOut(duration: 0.2) : .linear(duration: 1)) : nil, value: sampling)
            Circle()
                .fill(.white)
                .frame(width: 14, height: 14)
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var panel: some View {
        switch step {
        case .intro:
            card(symbol: "eye", title: L("校准视线"),
                 text: L("保持头部不动，依次注视屏幕上出现的 7 个白点，大约需要 15 秒。\n校准后，「跟着视线对焦」会让你注视的那一层保持清晰。")) {
                if tracker.status == .tracking {
                    primary(L("开始")) { begin() }
                } else if let why = tracker.status.stopText {
                    VStack(spacing: 12) {
                        Text(why)
                            .font(.footnote.weight(.medium))
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                        if tracker.status == .denied {
                            primary(L("打开设置")) {
                                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                            }
                        }
                    }
                } else {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                        Text(L("请正对前置摄像头…"))
                            .font(.footnote)
                            .foregroundStyle(.white.opacity(0.7))
                    }
                    .frame(minHeight: 44)
                }
            }
        case .point(let i):
            Text(L("注视白点 \(i + 1)/\(Self.targets.count)"))
                .font(.footnote.weight(.medium).monospacedDigit())
                .foregroundStyle(.white.opacity(0.6))
                .contentTransition(.numericText())
                .allowsHitTesting(false)
        case .test(let error):
            card(symbol: "checkmark.circle", title: L("校准完成"),
                 text: L("平均偏差约为屏幕的 \(max(1, Int((error * 100).rounded())))%。光点会跟着你的视线移动；如果对不上，可以重新校准。")) {
                HStack(spacing: 10) {
                    secondary(L("重新校准")) { again() }
                    primary(L("完成")) { close() }
                }
            }
        case .failed(let why):
            card(symbol: "exclamationmark.circle", title: L("无法完成校准"), text: why) {
                HStack(spacing: 10) {
                    secondary(L("取消")) { close() }
                    primary(L("再试一次")) { again() }
                }
            }
        }
    }

    /// symbol：标题上面一枚符号（开始前「眼睛」、完成「对勾」、失败「感叹号」），一眼看出是哪一步
    private func card<Actions: View>(symbol: String, title: String, text: String,
                                     @ViewBuilder actions: () -> Actions) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.title2.weight(.semibold))
                .foregroundStyle(.white.opacity(0.9))
                .accessibilityHidden(true)
            Text(title)
                .font(.headline)
            Text(text)
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.85))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            actions()
                .padding(.top, 4)
        }
        .foregroundStyle(.white)
        .padding(20)
        .frame(maxWidth: 420)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    private func primary(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 22)
                .frame(minHeight: 44)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .glassEffect(.regular.tint(.white.opacity(0.25)).interactive(), in: Capsule())
    }

    private func secondary(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 18)
                .frame(minHeight: 44)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .glassEffect(.regular.interactive(), in: Capsule())
    }

    private func close() {
        run?.cancel()
        run = nil
        tracker.gazeSink = nil
        onClose()
    }

    /// 再来一轮：这会儿追得到眼睛就直接开始；不然回到第一步（那里写着在等什么、为什么停着）
    private func again() {
        if tracker.status == .tracking {
            begin()
        } else {
            withAnimation(.easeOut(duration: 0.25)) { step = .intro }
        }
    }

    /// 一轮校准：7 个点依次看，每个点最多试两次；拟合、存起来、进测试
    private func begin() {
        run?.cancel()
        tracker.gazeBlinks = 0
        run = Task { @MainActor in
            var rows: [(feature: GazeFeature, target: CGPoint)] = []
            for (i, point) in Self.targets.enumerated() {
                var got: GazeFeature?
                var frames = 0
                // 追踪停了（过热、摄像头被收回）就不用再等
                for _ in 0..<2 where tracker.status.stopText == nil {
                    sampling = false
                    withAnimation(.easeOut(duration: 0.25)) { step = .point(i) }
                    if UIAccessibility.isVoiceOverRunning {
                        UIAccessibility.post(notification: .announcement, argument: L("注视白点 \(i + 1)/\(Self.targets.count)"))
                    }
                    try? await Task.sleep(for: .milliseconds(700))
                    if Task.isCancelled { return }
                    let box = GazeSampleBox()
                    tracker.gazeSink = { box.items.append($0) }
                    sampling = true
                    let from = Date()
                    try? await Task.sleep(for: .milliseconds(1000))
                    // 一般 1 秒收得到几十帧；设备很热时系统会把前置摄像头降到一秒几帧：不够就多等一会儿
                    while box.items.count < Self.enough, Date().timeIntervalSince(from) < 2.5, !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                    tracker.gazeSink = nil
                    sampling = false
                    if Task.isCancelled { return }
                    frames += box.items.count
                    if box.items.count >= Self.enough {
                        got = GazeModel.median(box.items)
                        break
                    }
                }
                guard let got else {
                    Perf.log("gaze calibration: point \(i + 1) failed, \(frames) frames, \(tracker.gazeBlinks) blinks, \(tracker.source?.rawValue ?? "-"), \(tracker.status)")
                    Haptics.error()
                    withAnimation { step = .failed(tracker.status.stopText ?? L("无法识别你注视第 \(i + 1) 个白点时的眼睛。请正对屏幕，在光线更亮的地方再试一次。")) }
                    return
                }
                rows.append((feature: got, target: point))
            }
            // 偏差是「留一个点」量的（GazeModel.fit）：平均超过屏幕的 20% 就算没校准好
            let fitted = GazeModel.fit(rows)
            Perf.log("gaze calibration: error \(fitted.map { String(format: "%.3f", $0.error) } ?? "-"), \(tracker.gazeBlinks) blinks, \(tracker.source?.rawValue ?? "-")")
            guard let model = fitted, model.error < 0.2 else {
                Haptics.error()
                withAnimation { step = .failed(L("视线和白点的位置对不上。请保持头部不动，注视每个白点，然后再试一次。")) }
                return
            }
            tracker.saveGaze(model)
            gazeSeen.last = Date()
            Haptics.success()
            withAnimation { step = .test(model.error) }
        }
    }
}

/// 视线测试：最近一次认到眼睛的时刻
private final class GazeSeenBox {
    var last = Date()

    @discardableResult
    func mark(_ date: Date) -> Bool {
        last = date
        return true
    }
}

/// 收样本用的盒子（追踪那边每帧往里放）
private final class GazeSampleBox {
    var items: [GazeFeature] = []
}
