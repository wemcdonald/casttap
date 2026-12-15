import Foundation
import CommonCrypto
import Security

/// Cast Streaming AES-128-CTR per-frame payload encryption matching Chromium/OpenScreen
/// (`cast/streaming/impl/frame_crypto.cc`).
///
/// Nonce derivation:
/// - 16-byte buffer initialized to 0
/// - Bytes 8..11 written with big-endian `frameId` (lower 32 bits)
/// - All 16 bytes XORed with `ivMask`
/// - Encrypted with AES-128-CTR (big-endian counter increment)
public struct CastFrameCrypto: Equatable {
    public static let keySize = 16

    public let key: [UInt8]
    public let ivMask: [UInt8]

    public var keyHex: String {
        Self.hexString(from: key)
    }

    public var ivMaskHex: String {
        Self.hexString(from: ivMask)
    }

    public init(key: [UInt8], ivMask: [UInt8]) {
        precondition(key.count == Self.keySize, "AES-128 key must be 16 bytes")
        precondition(ivMask.count == Self.keySize, "AES IV mask must be 16 bytes")
        self.key = key
        self.ivMask = ivMask
    }

    public static func generateRandom() -> CastFrameCrypto {
        var key = [UInt8](repeating: 0, count: keySize)
        var mask = [UInt8](repeating: 0, count: keySize)
        _ = SecRandomCopyBytes(kSecRandomDefault, keySize, &key)
        _ = SecRandomCopyBytes(kSecRandomDefault, keySize, &mask)
        return CastFrameCrypto(key: key, ivMask: mask)
    }

    /// Computes the 16-byte AES-128-CTR initial counter block (nonce) for `frameId`.
    public func nonce(forFrameId frameId: UInt32) -> [UInt8] {
        var iv = [UInt8](repeating: 0, count: Self.keySize)
        iv[8]  = UInt8((frameId >> 24) & 0xFF)
        iv[9]  = UInt8((frameId >> 16) & 0xFF)
        iv[10] = UInt8((frameId >> 8) & 0xFF)
        iv[11] = UInt8(frameId & 0xFF)
        for i in 0..<Self.keySize {
            iv[i] ^= ivMask[i]
        }
        return iv
    }

    /// Encrypts (or decrypts, as AES-CTR is symmetric) a frame payload for `frameId`.
    public func encrypt(_ plaintext: Data, frameId: UInt32) -> Data {
        crypt(plaintext, frameId: frameId)
    }

    /// Decrypts a frame payload for `frameId`.
    public func decrypt(_ ciphertext: Data, frameId: UInt32) -> Data {
        crypt(ciphertext, frameId: frameId)
    }

    private func crypt(_ input: Data, frameId: UInt32) -> Data {
        guard !input.isEmpty else { return Data() }

        let iv = nonce(forFrameId: frameId)
        var cryptor: CCCryptorRef?
        let createStatus = CCCryptorCreateWithMode(
            CCOperation(kCCEncrypt),
            CCMode(kCCModeCTR),
            CCAlgorithm(kCCAlgorithmAES),
            CCPadding(ccNoPadding),
            iv,
            key,
            Self.keySize,
            nil,
            0,
            0,
            CCModeOptions(kCCModeOptionCTR_BE),
            &cryptor
        )
        guard createStatus == kCCSuccess, let cryptor else {
            return Data()
        }
        defer { CCCryptorRelease(cryptor) }

        var output = Data(count: input.count)
        var dataOutMoved: Int = 0

        let updateStatus: CCCryptorStatus = input.withUnsafeBytes { inRaw in
            output.withUnsafeMutableBytes { outRaw in
                CCCryptorUpdate(
                    cryptor,
                    inRaw.baseAddress,
                    inRaw.count,
                    outRaw.baseAddress,
                    outRaw.count,
                    &dataOutMoved
                )
            }
        }
        guard updateStatus == kCCSuccess else {
            return Data()
        }
        if dataOutMoved < output.count {
            output.removeSubrange(dataOutMoved..<output.count)
        }
        return output
    }

    public static func hexString(from bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}
