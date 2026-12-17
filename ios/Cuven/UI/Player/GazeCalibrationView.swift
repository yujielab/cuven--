import SwiftUI

// MARK: - 视线校准（7 点）
//
// 用户要求「允许使用前校准眼睛 类似iphone眼动追踪」（当时画了 7 个点），2026-12-17「直接完整的增强追踪」：
// 头别动，眼睛依次看屏幕上 7 个白点（正中、四个角、左右两边）。每个点先等 0.7 秒（眼睛跳过去、停稳），再收 1 秒的样本
// （眨眼的帧不要；不够就这个点再来一次）。拟合好（GazeCalibration.swift）马上进视线测试：一个光点跟着你看的地方走，
// 对不上可以重来。按追踪方式、摄像头、界面方向各存一份（HeadTracker.saveGaze），换了方向要再校准一次。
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

    @State private var step: Step = .intro
    @State private var run: Task<Void, Never>?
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
                            .transition(.opacity)
                            .id(i)
                    }
                    if case .test = step {
                        TimelineView(.animation) { _ in
                            if let g = tracker.gazeNow() {
                                Circle()
                                    .fill(.white.opacity(0.9))
                                    .frame(width: 22, height: 22)
                                    .shadow(color: .white.opacity(0.8), radius: 14)
                                    .position(x: g.x * size.width, y: g.y * size.height)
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
                        Button("取消") { close() }
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .frame(height: 38)
                            .glassEffect(.regular.interactive(), in: Capsule())
                        Spacer()
                    }
                    Spacer()
                    panel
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
        .onDisappear {
            run?.cancel()
            tracker.gazeSink = nil
        }
    }

    /// 要看的那个点：白芯 + 一圈
    private var target: some View {
        ZStack {
            Circle()
                .stroke(.white.opacity(0.45), lineWidth: 2)
                .frame(width: 40, height: 40)
            Circle()
                .fill(.white)
                .frame(width: 14, height: 14)
        }
    }

    @ViewBuilder
    private var panel: some View {
        switch step {
        case .intro:
            card(title: "校准视线",
                 text: "让 Cuven 知道你在看屏幕的哪里：头尽量别动，眼睛依次盯住出现的 7 个白点，大约 15 秒。校准以后，「跟着视线对焦」会让你正看着的那一层清楚、另一层微微虚，像眼睛真的在对焦。") {
                if tracker.status == .tracking {
                    primary("开始") { begin() }
                } else {
                    Text("先让前置摄像头看到你的脸…")
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.7))
                }
            }
        case .point(let i):
            Text("盯住白点（\(i + 1) / \(Self.targets.count)）")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white.opacity(0.6))
                .allowsHitTesting(false)
        case .test(let error):
            card(title: "校准好了",
                 text: "平均偏差约屏幕的 \(max(1, Int((error * 100).rounded())))%。看看光点是不是跟着你看的地方走；对不上可以重新校准。") {
                HStack(spacing: 10) {
                    secondary("重新校准") { begin() }
                    primary("完成") { close() }
                }
            }
        case .failed(let why):
            card(title: "没校准好", text: why) {
                HStack(spacing: 10) {
                    secondary("取消") { close() }
                    primary("再试一次") { begin() }
                }
            }
        }
    }

    private func card<Actions: View>(title: String, text: String, @ViewBuilder actions: () -> Actions) -> some View {
        VStack(spacing: 10) {
            Text(title)
                .font(.system(size: 17, weight: .semibold))
            Text(text)
                .font(.system(size: 13))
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
                .font(.system(size: 15, weight: .semibold))
                .padding(.horizontal, 22)
                .frame(height: 38)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .glassEffect(.regular.tint(.white.opacity(0.25)).interactive(), in: Capsule())
    }

    private func secondary(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 15, weight: .medium))
                .padding(.horizontal, 18)
                .frame(height: 38)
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

    /// 一轮校准：7 个点依次看，每个点最多试两次；拟合、存起来、进测试
    private func begin() {
        run?.cancel()
        run = Task { @MainActor in
            var rows: [(feature: GazeFeature, target: CGPoint)] = []
            for (i, point) in Self.targets.enumerated() {
                var got: GazeFeature?
                for _ in 0..<2 {
                    withAnimation(.easeOut(duration: 0.25)) { step = .point(i) }
                    try? await Task.sleep(for: .milliseconds(700))
                    if Task.isCancelled { return }
                    let box = GazeSampleBox()
                    tracker.gazeSink = { box.items.append($0) }
                    try? await Task.sleep(for: .milliseconds(1000))
                    tracker.gazeSink = nil
                    if Task.isCancelled { return }
                    if box.items.count >= 8 {
                        got = GazeModel.median(box.items)
                        break
                    }
                }
                guard let got else {
                    withAnimation { step = .failed("第 \(i + 1) 个点没看清你的眼睛。脸对着屏幕、光线亮一点，再试一次。") }
                    return
                }
                rows.append((feature: got, target: point))
            }
            // 偏差是「留一个点」量的（GazeModel.fit）：平均超过屏幕的 20% 就算没校准好
            guard let model = GazeModel.fit(rows), model.error < 0.2 else {
                withAnimation { step = .failed("这一次的视线对不上。头尽量别动、眼睛盯住每个点，再试一次。") }
                return
            }
            tracker.saveGaze(model)
            withAnimation { step = .test(model.error) }
        }
    }
}

/// 收样本用的盒子（追踪那边每帧往里放）
private final class GazeSampleBox {
    var items: [GazeFeature] = []
}
