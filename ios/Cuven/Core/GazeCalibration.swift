import CoreGraphics
import Foundation

// MARK: - 视线校准的模型
//
// 用户要求「允许使用前校准眼睛 类似iphone眼动追踪」（当时画了 7 个点），后来「直接完整的增强追踪」：
// 追踪那边每一帧给视线的原始特征（HeadTracker.swift / HeadARSource.swift）：
// · ARKit：视线从两眼中点射出去、打到屏幕所在平面上的点（米，按屏幕摆正：x 向右、y 向上）；
// · Vision：瞳孔在两个眼角之间的位置（横、竖，按眼宽算的比例）；
// 再加上头在画面里的偏移（头挪了，看同一处时眼睛转的角度不一样）。校准时眼睛依次看屏幕上 7 个已知的点，
// 每个点取中位数，用岭回归拟合「特征 → 屏幕上的位置（0…1，左上为原点）」。线性的：摄像头坐标和屏幕坐标之间差一个旋转 / 翻转、
// 摄像头离屏幕中心多远、屏幕多大，都在拟合里吸收掉，不用查每种机型的尺寸。按追踪方式、摄像头、界面方向各存一份。

/// 一帧的视线特征
struct GazeFeature: Sendable {
    /// 视线的原始量（ARKit：打在屏幕平面上的点；Vision：瞳孔在眼角之间的位置）
    var g0: Double
    var g1: Double
    /// 头在画面里的偏移（HeadTracker 的单位，±1 ≈ 12 厘米）
    var ex: Double
    var ey: Double

    var vector: [Double] { [g0, g1, ex, ey] }
}

/// 特征 → 屏幕位置（0…1）的线性模型（先标准化，再岭回归）
struct GazeModel: Codable, Sendable {
    var mean: [Double]
    var scale: [Double]
    var wx: [Double]
    var wy: [Double]
    /// 校准点上的平均偏差（屏幕宽、高的比例）
    var error: Double

    func apply(_ f: GazeFeature) -> CGPoint {
        let v = f.vector
        guard mean.count == 4, scale.count == 4, wx.count == 5, wy.count == 5 else { return CGPoint(x: 0.5, y: 0.5) }
        var x = wx[4]
        var y = wy[4]
        for i in 0..<4 {
            let z = (v[i] - mean[i]) / scale[i]
            x += wx[i] * z
            y += wy[i] * z
        }
        return CGPoint(x: x, y: y)
    }

    /// 每个校准点一行：（这个点上特征的中位数，点在屏幕上的位置 0…1）。error 按「留一个点」量：拿另外 6 个点拟合、
    /// 看留下的那个点差多少（在拟合用过的点上量，5 个系数对 7 个点，总是很小、太乐观）
    static func fit(_ rows: [(feature: GazeFeature, target: CGPoint)]) -> GazeModel? {
        guard rows.count >= 5, var model = solve(rows) else { return nil }
        var total = 0.0
        var counted = 0
        for k in 0..<rows.count {
            var rest = rows
            rest.remove(at: k)
            guard let m = solve(rest) else { continue }
            let p = m.apply(rows[k].feature)
            total += hypot(Double(p.x - rows[k].target.x), Double(p.y - rows[k].target.y))
            counted += 1
        }
        model.error = counted > 0 ? total / Double(counted) : 1
        return model
    }

    /// 标准化 + 岭回归。头的偏移那两维不按校准时的散布放大、而且重罚：校准时头基本不动，散布只有 0.01 左右，
    /// 一放大，看片时头一挪视线就整个跑偏（审查时模拟：头挪 3 厘米，一半的情况偏出屏幕 30% 以上）
    private static func solve(_ rows: [(feature: GazeFeature, target: CGPoint)]) -> GazeModel? {
        guard rows.count >= 4 else { return nil }
        let X = rows.map { $0.feature.vector }
        var mean = [Double](repeating: 0, count: 4)
        var scale = [Double](repeating: 1, count: 4)
        for i in 0..<4 {
            var m = 0.0
            for r in X { m += r[i] }
            m /= Double(X.count)
            var v = 0.0
            for r in X { v += (r[i] - m) * (r[i] - m) }
            let sd = (v / Double(X.count)).squareRoot()
            mean[i] = m
            scale[i] = i >= 2 ? 1 : (sd > 1e-9 ? sd : 1)
        }
        var Z: [[Double]] = []
        for r in X {
            var z = [Double](repeating: 1, count: 5)
            for i in 0..<4 { z[i] = (r[i] - mean[i]) / scale[i] }
            Z.append(z)
        }
        // 视线两维轻轻罚，头的偏移两维重罚，常数项不罚
        let lambdas: [Double] = [0.08, 0.08, 1.0, 1.0]
        func axis(_ target: [Double]) -> [Double]? {
            var a = [[Double]](repeating: [Double](repeating: 0, count: 5), count: 5)
            var b = [Double](repeating: 0, count: 5)
            for (z, t) in zip(Z, target) {
                for i in 0..<5 {
                    b[i] += z[i] * t
                    for j in 0..<5 { a[i][j] += z[i] * z[j] }
                }
            }
            for i in 0..<4 { a[i][i] += lambdas[i] }
            return gauss(a, b)
        }
        guard let wx = axis(rows.map { Double($0.target.x) }), let wy = axis(rows.map { Double($0.target.y) }) else { return nil }
        return GazeModel(mean: mean, scale: scale, wx: wx, wy: wy, error: 0)
    }

    /// 高斯消元（5 × 5，选主元）
    private static func gauss(_ a0: [[Double]], _ b0: [Double]) -> [Double]? {
        var a = a0
        var b = b0
        let n = b.count
        for c in 0..<n {
            var p = c
            for r in c..<n where abs(a[r][c]) > abs(a[p][c]) { p = r }
            guard abs(a[p][c]) > 1e-12 else { return nil }
            a.swapAt(c, p)
            b.swapAt(c, p)
            for r in 0..<n where r != c {
                let f = a[r][c] / a[c][c]
                guard f != 0 else { continue }
                for k in c..<n { a[r][k] -= f * a[c][k] }
                b[r] -= f * b[c]
            }
        }
        return (0..<n).map { b[$0] / a[$0][$0] }
    }

    /// 一组特征的中位数（每一维各取）
    static func median(_ fs: [GazeFeature]) -> GazeFeature? {
        guard !fs.isEmpty else { return nil }
        func mid(_ xs: [Double]) -> Double {
            let s = xs.sorted()
            return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
        }
        return GazeFeature(g0: mid(fs.map(\.g0)), g1: mid(fs.map(\.g1)), ex: mid(fs.map(\.ex)), ey: mid(fs.map(\.ey)))
    }
}

/// 存在本机（不上传）：按「追踪方式 | 摄像头 | 界面方向」各一份
enum GazeStore {
    private static let key = "cuven_gaze_calibration_v1"

    static func load(_ id: String) -> GazeModel? {
        guard let data = UserDefaults.standard.dictionary(forKey: key)?[id] as? Data else { return nil }
        return try? JSONDecoder().decode(GazeModel.self, from: data)
    }

    static func save(_ model: GazeModel, for id: String) {
        guard let data = try? JSONEncoder().encode(model) else { return }
        var all = UserDefaults.standard.dictionary(forKey: key) ?? [:]
        all[id] = data
        UserDefaults.standard.set(all, forKey: key)
    }
}
