import Foundation
import CryptoKit
import Security
import CoreGraphics
import ImageIO

public struct DerivedKeys: Sendable {
    public let encKey: SymmetricKey
    public let lanAuthKey: SymmetricKey
    public let lanSpaceId: String
}

public enum SyncCryptoError: Error {
    case invalidEnvelope
    case invalidGroupKey
    case keychainError(OSStatus)
}

/// 严格对齐 spec/sync-protocol.md 与 spec/test-vectors.json 的加密、签名与硬件密钥托管模块。
public enum SyncCrypto {
    private static let hkdfSalt = Data("purepaste-v1".utf8)
    private static let keychainService = "com.purepaste.app"

    public static func generateGroupKey() -> Data {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes)
    }

    public static func deriveKeys(groupKey: Data) throws -> DerivedKeys {
        guard groupKey.count == 32 else { throw SyncCryptoError.invalidGroupKey }
        let inputKey = SymmetricKey(data: groupKey)
        let encKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: inputKey,
            salt: hkdfSalt,
            info: Data("purepaste/enc/v1".utf8),
            outputByteCount: 32
        )
        let lanAuthKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: inputKey,
            salt: hkdfSalt,
            info: Data("purepaste/lan-auth/v1".utf8),
            outputByteCount: 32
        )
        let spaceIdKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: inputKey,
            salt: hkdfSalt,
            info: Data("purepaste/lan-space/v1".utf8),
            outputByteCount: 16
        )
        let spaceIdHex = spaceIdKey.withUnsafeBytes { Data($0) }.map { String(format: "%02x", $0) }.joined()
        return DerivedKeys(encKey: encKey, lanAuthKey: lanAuthKey, lanSpaceId: spaceIdHex)
    }

    /// 派生稳定局域网端口 [23000, 49000]。
    public static func stableLanPort(deviceId: String) -> UInt16 {
        let digest = Data(SHA256.hash(data: Data("purepaste-port:\(deviceId)".utf8)))
        let prefix = (UInt16(digest[0]) << 8) | UInt16(digest[1])
        return 23000 + (prefix % 26001)
    }

    /// 封装 AES-256-GCM 密文：version(1B) | flags(1B) | nonce(12B) | ciphertext | tag(16B)。
    public static func sealEnvelope(plaintext: Data, encKey: SymmetricKey, aad: Data, flags: UInt8 = 0x00) throws -> Data {
        let nonce = AES.GCM.Nonce()
        let sealed = try AES.GCM.seal(plaintext, using: encKey, nonce: nonce, authenticating: aad)
        var out = Data([0x01, flags])
        out.append(contentsOf: nonce)
        out.append(sealed.ciphertext)
        out.append(sealed.tag)
        return out
    }

    public static func openEnvelope(envelope: Data, encKey: SymmetricKey, aadBuilder: (UInt8) -> Data) throws -> (Data, UInt8) {
        guard envelope.count >= 30, envelope[0] == 0x01 else { throw SyncCryptoError.invalidEnvelope }
        let flags = envelope[1]
        let nonceData = envelope.subdata(in: 2..<14)
        let tagStart = envelope.count - 16
        let ciphertext = envelope.subdata(in: 14..<tagStart)
        let tag = envelope.subdata(in: tagStart..<envelope.count)
        let box = try AES.GCM.SealedBox(nonce: try AES.GCM.Nonce(data: nonceData), ciphertext: ciphertext, tag: tag)
        let plaintext = try AES.GCM.open(box, using: encKey, authenticating: aadBuilder(flags))
        return (plaintext, flags)
    }

    public static func lanHmacSignature(method: String, path: String, timestamp: String, lanAuthKey: SymmetricKey) -> String {
        let input = Data("\(method)\(path)\(timestamp)".utf8)
        let mac = HMAC<SHA256>.authenticationCode(for: input, using: lanAuthKey)
        return Data(mac).map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256Hex(_ data: Data) -> String {
        Data(SHA256.hash(data: data)).map { String(format: "%02x", $0) }.joined()
    }

    public static func base64UrlEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func base64UrlDecode(_ str: String) -> Data? {
        var s = str.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let pad = (4 - s.count % 4) % 4
        s += String(repeating: "=", count: pad)
        return Data(base64Encoded: s)
    }

    /// 计算 64-bit 图片感知指纹 dHash（9x8 灰度差分，用于第 2 层防回环，免疫跨端图片重编码）。
    public static func computeDHash(imageData: Data) -> String? {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        let width = 9
        let height = 8
        var pixels = [UInt8](repeating: 0, count: width * height)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        var hash: UInt64 = 0
        var bit: UInt64 = 0
        for row in 0..<height {
            for col in 0..<(width - 1) {
                let left = pixels[row * width + col]
                let right = pixels[row * width + col + 1]
                if left > right {
                    hash |= (1 << bit)
                }
                bit += 1
            }
        }
        return String(format: "%016llx", hash)
    }

    public static func hammingDistance(_ hexA: String, _ hexB: String) -> Int {
        guard let a = UInt64(hexA, radix: 16), let b = UInt64(hexB, radix: 16) else { return 64 }
        return (a ^ b).nonzeroBitCount
    }

    // MARK: - Keychain 硬件级密钥托管

    public static func saveSecret(account: String, data: Data) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        var attrs = query
        attrs[kSecValueData as String] = data
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(attrs as CFDictionary, nil)
        guard status == errSecSuccess else { throw SyncCryptoError.keychainError(status) }
    }

    public static func loadSecret(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return nil }
        return result as? Data
    }
}
