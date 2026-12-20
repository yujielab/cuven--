import SwiftUI
import UIKit
import ImageIO

// MARK: - 账户被冻结的那一屏
//
// 用户要求（2026-12-20）：「允许后台人工冻结账号，被冻结的账户 App 会全屏模糊，在这个模糊的界面中钥匙 gif 作主视觉」，
// 大标题「你的账号被冻结」，下面说明和技术说明。字都是后台下发的（控制台用户详情的冻结卡里能改），这里原样显示。
// 盖在 App 最上层的那个窗口本身是透明的（MaintenanceLock）：这里铺一层系统材质，糊的就是底下的 App（主页、详情页……），
// 再压一层暗色让白字看得清。什么都点不了；解除冻结以后 MaintenanceLock 自己把这一层淡出。

struct FrozenScreen: View {
    let info: MaintenanceLock.Frozen
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = false

    var body: some View {
        GeometryReader { geo in
            let ins = geo.safeAreaInsets
            let fullWidth = geo.size.width + ins.leading + ins.trailing
            // 在整块屏幕上居中（用户要求：iPhone Duo 折起时右边是状态栏那一列，以前在剩下那一块里居中、整体偏左）：
            // 往那一列那边挪半个列宽；两边都空出那一列的宽度再加 24，字不会压到状态栏上
            let shift = (ins.trailing - ins.leading) / 2
            let room = fullWidth - 2 * (max(ins.leading, ins.trailing) + 24)
            // 钥匙是主视觉：屏宽的三成多，iPhone Duo 折起时约 160 点，iPad 上封顶 200
            let key = min(200, max(132, fullWidth * 0.34))
            ScrollView {
                VStack(spacing: 0) {
                    Spacer(minLength: 24)
                    FrozenKeyView(animated: !reduceMotion)
                        .frame(width: key, height: key)
                        .scaleEffect(shown || reduceMotion ? 1 : 0.86)
                        .accessibilityHidden(true)
                    Text(info.title)
                        .font(.title.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.top, 14)
                        .accessibilityAddTraits(.isHeader)
                    Text(info.message)
                        .font(.body)
                        .foregroundStyle(.white.opacity(0.82))
                        .padding(.top, 12)
                    Spacer(minLength: 32)
                    // 技术说明 / 落款：字小一号、淡一些，贴在屏幕最下面（用户要求）
                    Text(info.detail)
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.52))
                        .padding(.bottom, 16)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: min(440, max(220, room)))
                // 放得下：钥匙和字在正中、落款在最下面；字大（动态字体）放不下就能往下滑
                .frame(maxWidth: .infinity, minHeight: geo.size.height)
                .offset(x: shift)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(.hidden)
        }
        .background {
            ZStack {
                Rectangle().fill(.ultraThinMaterial)
                Color.black.opacity(0.38)
            }
            .ignoresSafeArea()
        }
        .contentShape(Rectangle())
        .opacity(shown ? 1 : 0)
        .onAppear {
            withAnimation(reduceMotion ? .easeOut(duration: 0.01) : .spring(response: 0.55, dampingFraction: 0.82)) { shown = true }
        }
        .preferredColorScheme(.dark)
    }
}

/// 钥匙动图（Resources/frozen-key.apng：用户给的 GIF 去掉白底，描边的抗锯齿边按白底反算透明度，压在模糊的底上没有白边）。
/// ImageIO 自己按帧解、按每帧的时长放（CGAnimateImageAtURLWithBlock），33 帧不一次全解进内存；「减弱动态效果」打开时只放第一帧。
/// 扩展名用 .apng 不用 .png：Xcode 会把 .png 压成苹果自己的格式，动画那几块可能丢掉
struct FrozenKeyView: UIViewRepresentable {
    var animated: Bool

    final class Coordinator {
        /// 视图拆掉了：下一帧回调时叫停
        var stopped = false
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIImageView {
        let v = UIImageView()
        v.contentMode = .scaleAspectFit
        for axis in [NSLayoutConstraint.Axis.horizontal, .vertical] {
            v.setContentHuggingPriority(.defaultLow, for: axis)
            v.setContentCompressionResistancePriority(.defaultLow, for: axis)
        }
        guard let url = Bundle.main.url(forResource: "frozen-key", withExtension: "apng") else { return v }
        if animated {
            let coordinator = context.coordinator
            // 回调在主线程上
            _ = CGAnimateImageAtURLWithBlock(url as CFURL, nil) { [weak v] _, frame, stop in
                MainActor.assumeIsolated {
                    guard let v, !coordinator.stopped else {
                        stop.pointee = true
                        return
                    }
                    v.image = UIImage(cgImage: frame)
                }
            }
        } else if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let first = CGImageSourceCreateImageAtIndex(source, 0, nil) {
            v.image = UIImage(cgImage: first)
        }
        return v
    }

    func updateUIView(_ uiView: UIImageView, context: Context) {}

    static func dismantleUIView(_ uiView: UIImageView, coordinator: Coordinator) {
        coordinator.stopped = true
    }
}
