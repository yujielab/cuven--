import SwiftUI
import UIKit

// 短剧这几页的字和颜色（用户要求 2026-12-15：「强调色改成亮粉色」「字体使用 Archivo，标题使用 Geist Mono Black 900 Italic」）。
// 字体在 Resources/Fonts（都是 OFL，许可证在同一个文件夹），Info.plist 的 UIAppFonts 登记。
// 两种字都没有中文：中文按差不多的粗细退到苹方（cascade list），不然中英混排一个粗一个细；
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

    /// 正文：Archivo
    static func text(_ size: CGFloat, _ weight: Weight = .regular, relativeTo style: UIFont.TextStyle = .body) -> Font {
        let name: String
        let cjk: String
        switch weight {
        case .regular:
            name = "Archivo-Regular"
            cjk = "PingFangSC-Regular"
        case .medium:
            name = "Archivo-Medium"
            cjk = "PingFangSC-Medium"
        case .semibold:
            name = "Archivo-SemiBold"
            cjk = "PingFangSC-Semibold"
        case .bold:
            name = "Archivo-Bold"
            cjk = "PingFangSC-Semibold"
        }
        return make(name, cjk: cjk, size: size, style: style)
    }

    /// 标题：Geist Mono Black Italic（中文退到苹方中粗）
    static func title(_ size: CGFloat, relativeTo style: UIFont.TextStyle = .headline) -> Font {
        make("GeistMono-BlackItalic", cjk: "PingFangSC-Semibold", size: size, style: style)
    }

    private static func make(_ name: String, cjk: String, size: CGFloat, style: UIFont.TextStyle) -> Font {
        let fallback = UIFontDescriptor(fontAttributes: [.name: cjk])
        let descriptor = UIFontDescriptor(fontAttributes: [.name: name, .cascadeList: [fallback]])
        let font = UIFontMetrics(forTextStyle: style).scaledFont(for: UIFont(descriptor: descriptor, size: size))
        return Font(font as CTFont)
    }
}
