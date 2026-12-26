import Foundation
public final class UNMutableNotificationContent: UNNotificationContent, @unchecked Sendable {}
public class UNNotificationContent: @unchecked Sendable {
    public init() {}
    public var title = "", body = "", threadIdentifier = "", userInfo: [AnyHashable: Any] = [:]
    public var sound: UNNotificationSound?
}
public final class UNNotificationSound: @unchecked Sendable { public class var `default`: UNNotificationSound { UNNotificationSound() } }
public struct UNAuthorizationOptions: OptionSet, Sendable { public let rawValue: Int; public init(rawValue: Int) { self.rawValue = rawValue }; public static let alert = Self(rawValue: 1), sound = Self(rawValue: 2), badge = Self(rawValue: 4) }
public struct UNNotificationPresentationOptions: OptionSet, Sendable { public let rawValue: Int; public init(rawValue: Int) { self.rawValue = rawValue }; public static let banner = Self(rawValue: 1), list = Self(rawValue: 2), sound = Self(rawValue: 4) }
public final class UNNotificationSettings: @unchecked Sendable { public enum S { case notDetermined, denied, authorized }; public var authorizationStatus: S { .denied } }
public final class UNNotificationTrigger {}
public final class UNNotificationRequest: @unchecked Sendable {
    public let identifier: String, content: UNNotificationContent
    public init(identifier: String, content: UNNotificationContent, trigger: UNNotificationTrigger?) { self.identifier = identifier; self.content = content }
}
public final class UNNotification: @unchecked Sendable { public let request: UNNotificationRequest; init(_ r: UNNotificationRequest) { request = r } }
public final class UNNotificationResponse: @unchecked Sendable { public let actionIdentifier: String, notification: UNNotification; init(_ n: UNNotification) { actionIdentifier = ""; notification = n } }
public let UNNotificationDefaultActionIdentifier = "x"
public protocol UNUserNotificationCenterDelegate: AnyObject {}
public final class UNUserNotificationCenter: @unchecked Sendable {
    public class func current() -> UNUserNotificationCenter { UNUserNotificationCenter() }
    public weak var delegate: UNUserNotificationCenterDelegate?
    public func notificationSettings() async -> UNNotificationSettings { UNNotificationSettings() }
    public func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool { false }
    /// 发过的（测试里查）
    nonisolated(unsafe) public static var sent: [UNNotificationRequest] = []
    public func add(_ r: UNNotificationRequest, withCompletionHandler: (@Sendable (Error?) -> Void)? = nil) { Self.sent.append(r) }
}
