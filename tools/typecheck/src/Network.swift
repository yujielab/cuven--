@_exported import Foundation
public final class NWConnection: @unchecked Sendable {
    public enum State: Sendable { case setup, ready, preparing, cancelled, waiting(Error), failed(Error) }
    public init(host: NWEndpoint.Host, port: NWEndpoint.Port, using: NWParameters) {}
    public var stateUpdateHandler: (@Sendable (State) -> Void)?
    public var currentPath: NWPath?
    public func start(queue: DispatchQueue) {}
    public func receive(minimumIncompleteLength: Int, maximumLength: Int, completion: @escaping @Sendable (Data?, ContentContext?, Bool, Error?) -> Void) {}
    public final class ContentContext: @unchecked Sendable { public static let finalMessage = ContentContext(), defaultMessage = ContentContext() }
    public enum SendCompletion { case contentProcessed(@Sendable (Error?) -> Void), idempotent }
    public func send(content: Data?, contentContext: ContentContext = .defaultMessage, isComplete: Bool = true, completion: SendCompletion) {}
    public func cancel() {}
}
public enum NWEndpoint: Hashable, Sendable {
    case hostPort(host: Host, port: Port)
    public struct Host: Hashable, Sendable { public init(_ s: String) {}; public enum X { case ipv4(IPv4Address) } }
    public struct Port: Hashable, Sendable { public init?(rawValue: UInt16) {}; public init?(_ s: String) {} }
}
public struct IPv4Address: Hashable, Sendable { public init?(_ s: String) {} }
public final class NWParameters: @unchecked Sendable { public static var udp: NWParameters { NWParameters() }; public static var tcp: NWParameters { NWParameters() } }
public struct NWPath: Sendable { public var localEndpoint: NWEndpoint? { nil } }
