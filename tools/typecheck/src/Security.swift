@_exported import Foundation
import FoundationNetworking
public final class SecTrust {}
public final class SecCertificate {}
public typealias CFError = Error
public func SecTrustEvaluateWithError(_ t: SecTrust, _ e: UnsafeMutablePointer<CFError?>?) -> Bool { true }
public func SecTrustCopyCertificateChain(_ t: SecTrust) -> NSArray? { nil }
public func SecCertificateCopyData(_ c: SecCertificate) -> NSData { NSData() }
public extension URLProtectionSpace { var serverTrust: SecTrust? { nil } }
public extension URLCredential { convenience init(trust: SecTrust) { self.init(user: "", password: "", persistence: .none) } }
