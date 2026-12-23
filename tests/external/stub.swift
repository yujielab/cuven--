import Foundation

// 界面语言那一块（ios/Shared/L10n）离不开 App：这里只给中文原文
enum L10n {
    static let locale = Locale(identifier: "zh-Hans")
    static func t(_ s: String) -> String { s }
}

func L(_ s: String) -> String { s }
func L(_ s: String, _ context: String) -> String { s }
