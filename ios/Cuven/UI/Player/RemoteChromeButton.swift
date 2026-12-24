import SwiftUI
import UIKit

/// 播放器顶上那一排系统控件里的「在其他设备上播放」：看到一半换到自己的 iPad 上接着看。
/// 和「一起看」那颗（WatchChromeButton）是同一格，那颗一起看时才有、这颗不在一起看时才有，只会有一颗，所以那颗放得下的地方它都放得下；
/// 只有一个图标，比那颗还窄。没有别的设备开着、这一部送不过去时不出现
@MainActor
final class RemoteChromeButton {
    private weak var root: UIView?
    private var button: UIButton?
    private var isOn = false
    private var checked = Date.distantPast
    /// 按钮本身：立方体那边找系统控件时跳过它。没出现时是 nil
    var view: UIView? { isOn ? button : nil }

    func install(in vc: UIViewController) {
        root = vc.view
        var cfg = UIButton.Configuration.glass()
        cfg.image = UIImage(systemName: "ipad.and.iphone", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold))
        cfg.baseForegroundColor = .white
        cfg.cornerStyle = .capsule
        cfg.contentInsets = .zero
        let b = UIButton(configuration: cfg, primaryAction: UIAction { _ in
            Haptics.selection()
            PlayerCoordinator.shared.sendAway()
        })
        b.alpha = 0
        b.isHidden = true
        b.accessibilityLabel = L("在其他设备上播放")
        b.accessibilityIdentifier = "player-remote"
        vc.view.addSubview(b)
        button = b
    }

    /// 每一帧（立方体按钮那边调）：slot 是立方体右边那一格；visibility 是系统控件这会儿看得见多少（0…1）
    func place(_ slot: CGRect?, visibility: CGFloat) {
        guard let b = button, let root else { return }
        // 有没有别的设备、送不送得过去：半秒看一次就够。开始一起看了马上让出这一格，两颗不能同时在
        if Date().timeIntervalSince(checked) > 0.5 || isOn && WatchParty.shared.inRoom {
            checked = Date()
            let on = PlayerCoordinator.shared.canSendAway
            if on != isOn {
                isOn = on
                b.isHidden = !on
            }
        }
        // 右边还要留给音量那一颗：挨得太近就不放
        guard isOn, let slot, slot.maxX + 72 <= root.bounds.width - root.safeAreaInsets.right else {
            if b.alpha != 0 { b.alpha = 0 }
            return
        }
        if b.frame != slot { b.frame = slot }
        if abs(b.alpha - visibility) > 0.01 { b.alpha = visibility }
        b.isUserInteractionEnabled = visibility > 0.5
    }

    /// 系统播放器自己也往 view 里加东西：每次排版放回上面
    func keepOnTop() {
        if let b = button, let r = root { r.bringSubviewToFront(b) }
    }
}
