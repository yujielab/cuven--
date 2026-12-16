import SwiftUI
import UIKit

// 短剧这几页的字和颜色。
// 字体：系统字体（西文 SF、中文苹方，系统自己配）。用户要求 2026-12-16「移除自定义字体」，
// 原来的 Archivo（正文）和 Geist Mono Black Italic（标题）连同字体文件一起去掉了。
// 字号跟着系统的「更大字体」一起放大（UIFontMetrics）。
enum ShortStyle {
    /// 强调色 #161620（用户要求 2026-12-15，原来是亮粉）：很深的蓝黑。用在白色主按钮（继续播放、当前、正在看的那一集）的字上、
    /// 展开时「×」的底；黑底上的细线、进度、选中的圈、标签用白色（这么深的颜色画在黑底上就看不见了）
    static let accent = Color(red: 22 / 255, green: 22 / 255, blue: 32 / 255)
    /// 卡片、面板的底
    static let surface = Color.white.opacity(0.06)

    enum Weight {
        case regular, medium, semibold, bold
    }

    /// 正文
    static func text(_ size: CGFloat, _ weight: Weight = .regular, relativeTo style: UIFont.TextStyle = .body) -> Font {
        let w: UIFont.Weight
        switch weight {
        case .regular: w = .regular
        case .medium: w = .medium
        case .semibold: w = .semibold
        case .bold: w = .bold
        }
        return make(UIFont.systemFont(ofSize: size, weight: w), style: style)
    }

    /// 标题：系统字体粗体
    static func title(_ size: CGFloat, relativeTo style: UIFont.TextStyle = .headline) -> Font {
        make(UIFont.systemFont(ofSize: size, weight: .bold), style: style)
    }

    private static func make(_ font: UIFont, style: UIFont.TextStyle) -> Font {
        Font(UIFontMetrics(forTextStyle: style).scaledFont(for: font) as CTFont)
    }
}
