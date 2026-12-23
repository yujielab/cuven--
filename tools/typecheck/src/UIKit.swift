@_exported import Observation
@_exported import Foundation
@_exported import FoundationNetworking
public struct UIBackgroundTaskIdentifier: Hashable, Sendable { public static let invalid = UIBackgroundTaskIdentifier() }
@MainActor public class UIResponder {}
@MainActor public final class UIApplication: UIResponder {
    public static let shared = UIApplication()
    public enum State: Int, Sendable { case active, inactive, background }
    public var applicationState: State { .active }
    public nonisolated static let didEnterBackgroundNotification = Notification.Name("a"), willEnterForegroundNotification = Notification.Name("b"),
        didBecomeActiveNotification = Notification.Name("c"), willResignActiveNotification = Notification.Name("d")
    public func beginBackgroundTask(withName: String?, expirationHandler: (@MainActor @Sendable () -> Void)? = nil) -> UIBackgroundTaskIdentifier { .invalid }
    public func endBackgroundTask(_ i: UIBackgroundTaskIdentifier) {}
}
@MainActor public final class UIDevice {
    public static let current = UIDevice()
    public var name: String { "test" }; public var identifierForVendor: UUID? { nil }
    public enum Idiom { case phone, pad }
    public var userInterfaceIdiom: Idiom { .phone }
}
