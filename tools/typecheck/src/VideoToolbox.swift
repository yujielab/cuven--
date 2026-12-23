public typealias CMVideoCodecType = UInt32
public let kCMVideoCodecType_AV1: CMVideoCodecType = 1, kCMVideoCodecType_DolbyVisionHEVC: CMVideoCodecType = 2
public func VTIsHardwareDecodeSupported(_ t: CMVideoCodecType) -> Bool { true }
