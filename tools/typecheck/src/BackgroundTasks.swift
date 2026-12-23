@_exported import Foundation
public class BGTaskRequest { public var earliestBeginDate: Date? }
public final class BGAppRefreshTaskRequest: BGTaskRequest { public init(identifier: String) {} }
public final class BGProcessingTaskRequest: BGTaskRequest { public init(identifier: String) {}; public var requiresNetworkConnectivity = false, requiresExternalPower = false }
public final class BGTaskScheduler: @unchecked Sendable { public static let shared = BGTaskScheduler(); public func submit(_ r: BGTaskRequest) throws {}; public func cancel(taskRequestWithIdentifier: String) {} }
