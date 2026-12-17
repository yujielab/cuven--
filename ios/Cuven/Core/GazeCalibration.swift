import CoreGraphics
import Foundation

// MARK: - 视线校准的模型
//
// 用户要求「允许使用前校准眼睛 类似iphone眼动追踪」（当时画了 7 个点），后来「直接完整的增强追踪」：
// 追踪那边每一帧给视线的原始特征（HeadTracker.swift / HeadARSource.swift）：
// · ARKit：视线从两眼中点射出去、打到摄像头所在平面上的点（米，摄像头坐标）；
// · Vision：瞳孔在两个眼角之间的位置（横、竖，按眼宽算的比例）；
// 再加上头在画面里的偏移（头挪了，看同一处时眼睛转的角度不一样）。校准时眼睛依次看屏幕上 7 个已知的点，
// 每个点取中位数，用岭回归拟合「特征 → 屏幕上的位置（0…1，左上为原点）」。线性的：摄像头坐标和屏幕坐标之间差一个旋转 / 翻转、
// 摄像头离屏幕中心多远、屏幕多大，都在拟合里吸收掉，不用查每种机型的尺寸。按追踪方式、摄像头、界面方向各存一份。

/// 一帧的视线特征
struct GazeFeature: Sendable {
    /// 视线的原始量（ARKit：打在摄像头平面上的点；Vision：瞳孔在眼角之间的位置）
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

    /// 每个校准点一行：（这个点上特征的中位数，点在屏幕上的位置 0…1）
    static func fit(_ rows: [(feature: GazeFeature, target: CGPoint)]) -> GazeModel? {
        guard rows.count >= 5 else { return nil }
        let X = rows.map { $0.feature.vector }
        var mean = [Double](repeating: 0, count: 4)
        var scale = [Double](repeating: 1, count: 4)
        for i in 0..<4 {
            let col = X.map { $0[i] }
            let m = col.reduce(0, +) / Double(col.count)
            let sd = (col.map { ($0 - m) * ($0 - m) }.reduce(0, +) / Double(col.count)).squareRoot()
            mean[i] = m
            scale[i] = sd > 1e-9 ? sd : 1
        }
        let Z = X.map { r in (0..<4).map { (r[$0] - mean[$0]) / scale[$0] } + [1] }
        // 7 个点、5 个系数：轻轻罚一下（常数项不罚），头没怎么动时「头的偏移」那两列不会乱跳
        let lambda = 0.08
        func solve(_ target: [Double]) -> [Double]? {
            var a = [[Double]](repeating: [Double](repeating: 0, count: 5), count: 5)
            var b = [Double](repeating: 0, count: 5)
            for (z, t) in zip(Z, target) {
                for i in 0..<5 {
                    b[i] += z[i] * t
                    for j in 0..<5 { a[i][j] += z[i] * z[j] }
                }
            }
            for i in 0..<4 { a[i][i] += lambda }
            return gauss(a, b)
        }
        guard let wx = solve(rows.map { Double($0.target.x) }), let wy = solve(rows.map { Double($0.target.y) }) else { return nil }
        var model = GazeModel(mean: mean, scale: scale, wx: wx, wy: wy, error: 0)
        var total = 0.0
        for r in rows {
            let p = model.apply(r.feature)
            total += hypot(Double(p.x - r.target.x), Double(p.y - r.target.y))
        }
        model.error = total / Double(rows.count)
        return model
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
