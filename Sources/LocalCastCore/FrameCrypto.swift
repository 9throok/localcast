import CommonCrypto
import Foundation

/// Cast encrypts every frame with AES-128 in counter mode. The counter starts at the stream's
/// IV mask XORed with the frame ID, written big-endian into bytes 8–11
/// (openscreen cast/streaming/impl/frame_crypto.cc).
public struct FrameCrypto {
    public let key: Data
    public let ivMask: Data

    public init(key: Data, ivMask: Data) {
        precondition(key.count == 16 && ivMask.count == 16, "Cast uses 16-byte AES keys and IV masks")
        self.key = key
        self.ivMask = ivMask
    }

    public func nonce(frameId: Int) -> Data {
        var nonce = [UInt8](ivMask)
        let id = UInt32(truncatingIfNeeded: frameId)
        nonce[8] ^= UInt8(id >> 24 & 0xff)
        nonce[9] ^= UInt8(id >> 16 & 0xff)
        nonce[10] ^= UInt8(id >> 8 & 0xff)
        nonce[11] ^= UInt8(id & 0xff)
        return Data(nonce)
    }

    public func crypt(_ data: Data, frameId: Int) -> Data {
        Self.aesCTR(key: key, counter: nonce(frameId: frameId), data: data)
    }

    static func aesCTR(key: Data, counter: Data, data: Data) -> Data {
        guard !data.isEmpty else { return Data() }
        var cryptor: CCCryptorRef?
        let created = key.withUnsafeBytes { keyBytes in
            counter.withUnsafeBytes { counterBytes in
                CCCryptorCreateWithMode(CCOperation(kCCEncrypt), CCMode(kCCModeCTR), CCAlgorithm(kCCAlgorithmAES),
                                        CCPadding(ccNoPadding), counterBytes.baseAddress, keyBytes.baseAddress, key.count,
                                        nil, 0, 0, CCModeOptions(kCCModeOptionCTR_BE), &cryptor)
            }
        }
        precondition(created == CCCryptorStatus(kCCSuccess), "AES-CTR setup failed (\(created))")
        defer { CCCryptorRelease(cryptor) }

        var output = Data(count: data.count)
        var written = 0
        let status = output.withUnsafeMutableBytes { out in
            data.withUnsafeBytes { input in
                CCCryptorUpdate(cryptor, input.baseAddress, data.count, out.baseAddress, out.count, &written)
            }
        }
        precondition(status == CCCryptorStatus(kCCSuccess) && written == data.count, "AES-CTR failed (\(status))")
        return output
    }
}
