import SwiftUI

// 短剧的加载动画（用户要求 2026-12-15：「短剧加载动画效果参考」，参考「极光粒子加载」录屏和逐帧分析）：
//   深色底上一条弧形极光（冰蓝、青绿、紫罗兰、玫红、暖金）从左上扫过中心到右下，扫过的地方照亮星尘、过后留一点余辉；
//   中间白色进度环（圆头、从正上方顺时针，底下垫一块深色圆，极光再亮也看得清）和百分比；底下一行流光字
//   （灰字上一道白光扫过，1.8 秒一趟；换状态时淡入淡出）。
// 几层分开画，但都由同一个时间驱动：星尘亮不亮看它离极光有多远，不是两套各放各的。
// 进度：数字朝真实进度先快后慢地追（指数逼近、只增不减），不超过它——事情没办完不显示 100%；
// 不知道进度时按时间涨，最多到 90%。极光在头 3 秒扫一趟就退场，之后每 5 秒再来一趟；星尘一直在、很淡。
// 系统开了「减弱动态效果」：只留进度环和不动的星尘。

private struct ShortStar {
    let x: Double
    let y: Double
    let r: Double
    let base: Double
    let period: Double
    let phase: Double
    let drift: Double
}

/// 星尘：随机均匀撒 380 颗，半径 0.4–1.6，平时很淡（0.02–0.12），各自 0.8–2.4 秒闪一次，慢慢往下飘（每秒 0–5 点）
private let shortStars: [ShortStar] = {
    var g = SystemRandomNumberGenerator()
    return (0..<380).map { _ in
        ShortStar(x: .random(in: 0...1, using: &g), y: .random(in: 0...1, using: &g),
                  r: .random(in: 0.4...1.6, using: &g), base: .random(in: 0.02...0.12, using: &g),
                  period: .random(in: 0.8...2.4, using: &g), phase: .random(in: 0...1, using: &g),
                  drift: .random(in: 0...5, using: &g))
    }
}()

struct ShortAuroraLoader: View {
    /// 真实进度 0…1；nil = 不知道（按时间涨，最多到 90%）
    var target: Double?
    var status: String
    /// 小一号（片单、搜索里用）：环小一点、圆角框起来
    var compact = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var begin = Date()
    /// 数字从哪儿开始往 target 追：上一次 target 变的时候显示到多少
    @State private var anchorAt = Date()
    @State private var anchorValue: Double = 0

    private static let aurora: [Color] = [
        Color(red: 0.55, green: 0.85, blue: 1.0),
        Color(red: 0.25, green: 0.95, blue: 0.80),
        Color(red: 0.62, green: 0.45, blue: 1.0),
        Color(red: 1.0, green: 0.42, blue: 0.70),
        Color(red: 1.0, green: 0.78, blue: 0.40),
    ]

    private static func smooth(_ a: Double, _ b: Double, _ x: Double) -> Double {
        let t = min(max((x - a) / (b - a), 0), 1)
        return t * t * (3 - 2 * t)
    }

    /// 该显示多少：真实进度就从锚点指数逼近（先快后慢、只增不减）；不知道就按时间涨到 90%
    private func value(for goal: Double?, at now: Date) -> Double {
        guard let goal else {
            return 0.9 * (1 - exp(-now.timeIntervalSince(begin) / 2.4))
        }
        let g = max(goal, anchorValue)
        return anchorValue + (g - anchorValue) * (1 - exp(-2.6 * now.timeIntervalSince(anchorAt)))
    }

    var body: some View {
        TimelineView(.animation) { tl in
            let t = tl.date.timeIntervalSince(begin)
            let p = min(max(value(for: target, at: tl.date), 0), 1)
            ZStack {
                Color(red: 0.10, green: 0.10, blue: 0.11)
                Canvas { ctx, size in draw(&ctx, size, t) }
                VStack(spacing: compact ? 14 : 20) {
                    ring(p)
                    shimmer(t)
                }
                .animation(.easeInOut(duration: 0.18), value: status)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: compact ? 24 : 0, style: .continuous))
        .onChange(of: target) { old, _ in
            // 目标变了：从现在显示到的地方（按变之前的目标算）接着追——数字不跳、不往回走
            let now = Date()
            anchorValue = max(anchorValue, value(for: old, at: now))
            anchorAt = now
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(status)
    }

    private func draw(_ ctx: inout GraphicsContext, _ size: CGSize, _ t: Double) {
        let w = Double(size.width)
        let h = Double(size.height)
        guard w > 1, h > 1 else { return }
        // 极光：5 秒一趟；0.2 秒起、3 秒扫完；中段最亮，后段慢慢退
        let tc = reduceMotion ? 0 : t.truncatingRemainder(dividingBy: 5.0)
        let s = min(max((tc - 0.2) / 2.8, 0), 1)
        let intensity = reduceMotion ? 0 : Self.smooth(0, 0.3, s) * (1 - Self.smooth(0.55, 1, s))
        // 弧的圆心在右下角外面，半径从够到左上角收到右下角：光带就从左上扫过中心到右下
        let cx = w * 1.2
        let cy = h * 1.1
        let r0 = hypot(cx + w * 0.25, cy + h * 0.25)
        let r1 = hypot(w * 0.2, h * 0.1)
        let r = r0 + (r1 - r0) * (0.5 - 0.5 * cos(Double.pi * s))
        let band: Double = compact ? 16 : 26
        if intensity > 0.01 {
            ctx.drawLayer { g in
                g.addFilter(.blur(radius: compact ? 18 : 28))
                g.blendMode = .screen
                for (i, color) in Self.aurora.enumerated() {
                    let rr = r + Double(i - 2) * band
                    guard rr > 4 else { continue }
                    var path = Path()
                    path.addArc(center: CGPoint(x: cx, y: cy), radius: CGFloat(rr),
                                startAngle: .degrees(176), endAngle: .degrees(274), clockwise: false)
                    g.stroke(path, with: .color(color.opacity(0.55 * intensity)), lineWidth: compact ? 30 : 46)
                }
            }
        }
        // 星尘：离光带越近越亮（窄的一圈 + 宽一点的余辉）
        let s1 = 2 * 55.0 * 55.0
        let s2 = 2 * 170.0 * 170.0
        for st in shortStars {
            let x = st.x * w
            let y = (st.y * h + (reduceMotion ? 0 : st.drift * t)).truncatingRemainder(dividingBy: h)
            let d = abs(hypot(x - cx, y - cy) - r)
            let lit = intensity * (0.75 * exp(-d * d / s1) + 0.25 * exp(-d * d / s2))
            let twinkle = reduceMotion ? 0.5 : 0.5 + 0.5 * sin(2 * Double.pi * (t / st.period + st.phase))
            let a = min(0.85, st.base * (0.6 + 0.4 * twinkle) + 0.8 * lit)
            let rect = CGRect(x: x - st.r, y: y - st.r, width: st.r * 2, height: st.r * 2)
            ctx.fill(Path(ellipseIn: rect), with: .color(.white.opacity(a)))
        }
    }

    private func ring(_ p: Double) -> some View {
        let d: CGFloat = compact ? 76 : 96
        let lw: CGFloat = compact ? 5 : 6.5
        return ZStack {
            Circle().fill(Color(white: 0.1))
            Circle().stroke(Color.white.opacity(0.12), lineWidth: lw)
            Circle()
                .trim(from: 0, to: max(0.002, p))
                .stroke(Color.white, style: StrokeStyle(lineWidth: lw, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text("\(Int(p * 100))%")
                .font(ShortStyle.text(compact ? 16 : 21, .semibold, relativeTo: .title3))
                .monospacedDigit()
                .foregroundStyle(.white)
        }
        .frame(width: d, height: d)
    }

    private func shimmer(_ t: Double) -> some View {
        let phase = CGFloat(reduceMotion ? 0.5 : t.truncatingRemainder(dividingBy: 1.8) / 1.8)
        let font = ShortStyle.text(compact ? 13 : 15, .medium, relativeTo: .subheadline)
        return Text(status)
            .font(font)
            .foregroundStyle(Color(white: 0.44))
            .overlay {
                GeometryReader { g in
                    LinearGradient(colors: [.clear, .white, .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: g.size.width * 0.5)
                        .offset(x: -g.size.width * 0.5 + phase * g.size.width * 1.5)
                }
                .mask(Text(status).font(font))
            }
            .id(status)
            .transition(.opacity)
    }
}
