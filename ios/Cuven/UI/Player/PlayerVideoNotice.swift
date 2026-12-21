import UIKit

// MARK: - 「无法显示画面」：片子有视频轨，却一直解不出画面
//
// 有的片子画面格式这台设备解不了（例：《菜单》这种杜比视界 P5 的 MP4），系统播放器照样放声音，画面那里只剩一个
// QuickTime 图标，看起来像是坏了、或者还在加载。这里在图标下面放一张小卡片说清楚：发生了什么、现在能做什么。
// 照 Apple HIG：状态信息放在出事的地方，不弹提醒框打断（Alerts / Feedback）；文字短、不用术语（Writing）；
// 减弱动态效果时直接出现、不位移（Motion）；读屏念出来（Accessibility）。

@MainActor
final class PlayerVideoNotice {
    private let card = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterialDark))
    private let icon = UIImageView()
    private let title = UILabel()
    private let detail = UILabel()
    private var installed = false

    func install(in overlay: UIView) {
        guard !installed else { return }
        installed = true
        card.translatesAutoresizingMaskIntoConstraints = false
        card.layer.cornerRadius = 18
        card.layer.cornerCurve = .continuous
        card.clipsToBounds = true
        card.alpha = 0
        card.isHidden = true
        card.isAccessibilityElement = true
        card.accessibilityTraits = .staticText

        icon.image = UIImage(systemName: "video.slash")
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .headline)
        icon.tintColor = .secondaryLabel
        icon.setContentHuggingPriority(.required, for: .horizontal)

        title.text = L("无法显示画面")
        title.font = .preferredFont(forTextStyle: .headline)
        title.adjustsFontForContentSizeCategory = true
        title.textColor = .label

        detail.text = L("此设备不支持这部影片的视频格式。声音会照常播放。")
        detail.font = .preferredFont(forTextStyle: .subheadline)
        detail.adjustsFontForContentSizeCategory = true
        detail.textColor = .secondaryLabel
        detail.numberOfLines = 0

        let heading = UIStackView(arrangedSubviews: [icon, title])
        heading.spacing = 8
        heading.alignment = .center
        let stack = UIStackView(arrangedSubviews: [heading, detail])
        stack.axis = .vertical
        stack.spacing = 4
        stack.alignment = .leading
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.contentView.addSubview(stack)
        overlay.addSubview(card)
        card.overrideUserInterfaceStyle = .dark

        // 放在图标下面是「最好」，不是「必须」：横着的矮屏、字放大时卡片放不下，就往上挪（底边和左右不让）
        let belowIcon = card.topAnchor.constraint(equalTo: overlay.centerYAnchor, constant: 72)
        belowIcon.priority = .defaultHigh
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: card.contentView.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: card.contentView.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: card.contentView.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: card.contentView.bottomAnchor, constant: -12),
            card.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            // QuickTime 图标在画面正中：卡片放在它下面，不挡住它
            belowIcon,
            card.topAnchor.constraint(greaterThanOrEqualTo: overlay.safeAreaLayoutGuide.topAnchor, constant: 20),
            card.widthAnchor.constraint(lessThanOrEqualToConstant: 380),
            card.leadingAnchor.constraint(greaterThanOrEqualTo: overlay.safeAreaLayoutGuide.leadingAnchor, constant: 20),
            card.trailingAnchor.constraint(lessThanOrEqualTo: overlay.safeAreaLayoutGuide.trailingAnchor, constant: -20),
            card.bottomAnchor.constraint(lessThanOrEqualTo: overlay.safeAreaLayoutGuide.bottomAnchor, constant: -20),
        ])
    }

    var isShown: Bool { !card.isHidden && card.alpha > 0 }

    func show() {
        guard installed, !isShown else { return }
        card.accessibilityLabel = L("\(title.text ?? "")。\(detail.text ?? "")")
        card.isHidden = false
        if UIAccessibility.isReduceMotionEnabled {
            UIView.animate(withDuration: 0.2) { self.card.alpha = 1 }
        } else {
            card.transform = CGAffineTransform(translationX: 0, y: 8)
            UIView.animate(withDuration: 0.45, delay: 0, usingSpringWithDamping: 0.9, initialSpringVelocity: 0) {
                self.card.alpha = 1
                self.card.transform = .identity
            }
        }
        UIAccessibility.post(notification: .announcement, argument: card.accessibilityLabel)
    }

    func hide() {
        guard installed, !card.isHidden else { return }
        UIView.animate(withDuration: 0.2, animations: { self.card.alpha = 0 }) { _ in
            if self.card.alpha == 0 { self.card.isHidden = true }
        }
    }
}
