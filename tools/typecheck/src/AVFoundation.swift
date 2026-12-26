import Foundation
public class AVPlayer { public class var eligibleForHDRPlayback: Bool { true } }
public struct AVMediaCharacteristic: Hashable, Sendable { public var raw: String; public init(_ s: String) { raw = s }
    public static let legible = Self("l"), audible = Self("a"), containsOnlyForcedSubtitles = Self("f"), describesVideoForAccessibility = Self("d"), transcribesSpokenDialogForAccessibility = Self("t"), isAuxiliaryContent = Self("x"), isOriginalContent = Self("o"), isMainProgramContent = Self("m") }
open class AVMediaSelectionOption: NSObject { public var displayName: String { "" }; public var extendedLanguageTag: String? { nil }; public var locale: Locale? { nil }
    public func hasMediaCharacteristic(_ c: AVMediaCharacteristic) -> Bool { false } }
open class AVMediaSelectionGroup: NSObject { public var options: [AVMediaSelectionOption] { [] }; open class func playableMediaSelectionOptions(from mediaSelectionOptions: [AVMediaSelectionOption]) -> [AVMediaSelectionOption] { mediaSelectionOptions }; public var defaultOption: AVMediaSelectionOption? { nil }; public var allowsEmptySelection: Bool { true } }
open class AVMediaSelection: NSObject { public func selectedMediaOption(in g: AVMediaSelectionGroup) -> AVMediaSelectionOption? { nil } }
open class AVAsset: NSObject, @unchecked Sendable { public func loadMediaSelectionGroup(for c: AVMediaCharacteristic) async throws -> AVMediaSelectionGroup? { nil } }
@MainActor open class AVPlayerItem: NSObject { public var asset: AVAsset { AVAsset() }; public var currentMediaSelection: AVMediaSelection { AVMediaSelection() }
    public nonisolated static let mediaSelectionDidChangeNotification = Notification.Name("media-selection")
    public func select(_ o: AVMediaSelectionOption?, in g: AVMediaSelectionGroup) {} }
