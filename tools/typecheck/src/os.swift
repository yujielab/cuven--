@_exported import Foundation
public struct Logger: Sendable { public init(subsystem: String, category: String) {}
    public func info(_ s: String) {}; public func error(_ s: String) {}; public func debug(_ s: String) {}; public func notice(_ s: String) {}; public func warning(_ s: String) {}; public func log(_ s: String) {} }
public final class OSAllocatedUnfairLock<State>: @unchecked Sendable {
    private let l = NSLock(); private var s: State
    public init(initialState: State) { s = initialState }
    public func withLock<R>(_ f: (inout State) throws -> R) rethrows -> R { l.lock(); defer { l.unlock() }; return try f(&s) }
}
