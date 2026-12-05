import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import Security
import X509
import libzstd

public struct DerivedKeys: Sendable {
    public let encKey: SymmetricKey
    public let lanAuthKey: SymmetricKey
    public let blobIdKey: SymmetricKey
    public let spaceId: String
    public let keyEpoch: Int

    /// 3C 完成 LAN 协议迁移前保留的源码兼容别名；值就是权威 space_id。
    public var lanSpaceId: String { spaceId }
}

public struct ImageFingerprint256: Sendable, Hashable {
    public let hashHex: String
    public let grayscale: [UInt8]
}

public enum PairingRole: String, Sendable {
    case applicant
    case approver
}

public struct PairingReveal: Sendable {
    public let role: PairingRole
    public let requestId: String
    public let deviceId: String
    public let publicKey: Data
    public let nonce: Data
    public let tlsSpkiSHA256: Data

    public var binding: String {
        [
            "2", role.rawValue, requestId, deviceId,
            SyncCrypto.base64UrlEncode(publicKey),
            SyncCrypto.base64UrlEncode(nonce),
            SyncCrypto.base64UrlEncode(tlsSpkiSHA256)
        ].joined(separator: "\n")
    }
}

public struct PairingEphemeral: Sendable {
    public let privateKey: P256.KeyAgreement.PrivateKey
    public let reveal: PairingReveal
    public let commitment: Data
}

public struct PairingSessionKeys: Sendable {
    public let pairKey: SymmetricKey
    public let transcriptHashHex: String
    public let sasCode: String
}

public struct DeviceIdentity {
    public let privateKey: SecKey
    public let certificate: SecCertificate
}

public enum SyncCryptoError: Error {
    case invalidEnvelope
    case invalidFlags
    case invalidGroupKey
    case invalidSpace
    case invalidPairingMaterial
    case invalidZstdFrame
    case zstdFailure(String)
    case keychainError(OSStatus)
}

/// Protocol Suite v2 的密码学原语。协议版本、crypto_profile 与 envelope_version 彼此独立。
public enum SyncCrypto {
    private static let keychainService = "com.purepaste.app"
    private static let envelopeVersion: UInt8 = 0x01
    private static let compressionFlag: UInt8 = 0x01

    public static func generateGroupKey() -> Data {
        randomData(count: 32)
    }

    public static func deriveKeys(groupKey: Data, spaceId: String, keyEpoch: Int) throws -> DerivedKeys {
        guard groupKey.count == 32 else { throw SyncCryptoError.invalidGroupKey }
        let normalizedSpaceId = spaceId.lowercased()
        guard UUID(uuidString: normalizedSpaceId) != nil, keyEpoch >= 1 else {
            throw SyncCryptoError.invalidSpace
        }
        let context = "\(normalizedSpaceId):\(keyEpoch)"
        let saltInput = Data("purepaste/kdf-salt/v1:\(normalizedSpaceId)".utf8)
        let salt = Data(SHA256.hash(data: saltInput))
        let material = SymmetricKey(data: groupKey)

        func derive(_ prefix: String) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(
                inputKeyMaterial: material,
                salt: salt,
                info: Data("\(prefix)\(context)".utf8),
                outputByteCount: 32
            )
        }

        return DerivedKeys(
            encKey: derive("purepaste/enc/v1:"),
            lanAuthKey: derive("purepaste/lan-auth/v1:"),
            blobIdKey: derive("purepaste/blob-id/v1:"),
            spaceId: normalizedSpaceId,
            keyEpoch: keyEpoch
        )
    }

    public static func blobId(plaintextSHA256Hex: String, blobIdKey: SymmetricKey) throws -> String {
        let digest = plaintextSHA256Hex.lowercased()
        guard digest.count == 64,
              digest.unicodeScalars.allSatisfy({ (48...57).contains($0.value) || (97...102).contains($0.value) }) else {
            throw SyncCryptoError.invalidPairingMaterial
        }
        let mac = HMAC<SHA256>.authenticationCode(
            for: Data("blob-id:\(digest)".utf8),
            using: blobIdKey
        )
        return hex(Data(mac))
    }

    /// version(1B) | flags(1B) | nonce(12B) | ciphertext | tag(16B)。flags bit0 表示先 Zstd level 3。
    public static func sealEnvelope(
        plaintext: Data,
        encKey: SymmetricKey,
        aad: Data,
        flags: UInt8 = 0,
        nonceData: Data? = nil
    ) throws -> Data {
        guard flags & ~compressionFlag == 0 else { throw SyncCryptoError.invalidFlags }
        let payload = flags & compressionFlag == 0 ? plaintext : try zstdCompress(plaintext)
        let nonce = try nonceData.map(AES.GCM.Nonce.init(data:)) ?? AES.GCM.Nonce()
        let sealed = try AES.GCM.seal(payload, using: encKey, nonce: nonce, authenticating: aad)
        var output = Data([envelopeVersion, flags])
        output.append(contentsOf: nonce)
        output.append(sealed.ciphertext)
        output.append(sealed.tag)
        return output
    }

    public static func openEnvelope(
        envelope: Data,
        encKey: SymmetricKey,
        maximumPlaintextBytes: Int? = nil,
        aadBuilder: (UInt8) -> Data
    ) throws -> (Data, UInt8) {
        guard envelope.count >= 30, envelope[0] == envelopeVersion else {
            throw SyncCryptoError.invalidEnvelope
        }
        let flags = envelope[1]
        guard flags & ~compressionFlag == 0 else { throw SyncCryptoError.invalidFlags }
        let tagStart = envelope.count - 16
        let box = try AES.GCM.SealedBox(
            nonce: AES.GCM.Nonce(data: envelope.subdata(in: 2..<14)),
            ciphertext: envelope.subdata(in: 14..<tagStart),
            tag: envelope.subdata(in: tagStart..<envelope.count)
        )
        let payload = try AES.GCM.open(box, using: encKey, authenticating: aadBuilder(flags))
        let maximum = maximumPlaintextBytes ?? Int.max
        guard maximum >= 0 else { throw SyncCryptoError.invalidEnvelope }
        if flags & compressionFlag == 0 {
            guard payload.count <= maximum else { throw SyncCryptoError.invalidEnvelope }
            return (payload, flags)
        }
        return (try zstdDecompress(payload, maximumOutputBytes: maximum), flags)
    }

    /// 图标专用格式：version | flags | key_epoch(4B BE) | nonce | ciphertext | tag。
    public static func sealAppIconEnvelope(
        plaintext: Data,
        keyEpoch: Int,
        encKey: SymmetricKey,
        aad: Data,
        nonceData: Data? = nil
    ) throws -> Data {
        guard (1...Int(Int32.max)).contains(keyEpoch) else { throw SyncCryptoError.invalidEnvelope }
        let nonce = try nonceData.map(AES.GCM.Nonce.init(data:)) ?? AES.GCM.Nonce()
        let sealed = try AES.GCM.seal(plaintext, using: encKey, nonce: nonce, authenticating: aad)
        let epoch = UInt32(keyEpoch).bigEndian
        var output = Data([envelopeVersion, 0])
        withUnsafeBytes(of: epoch) { output.append(contentsOf: $0) }
        output.append(contentsOf: nonce)
        output.append(sealed.ciphertext)
        output.append(sealed.tag)
        return output
    }

    public static func appIconEnvelopeKeyEpoch(_ envelope: Data) -> Int? {
        guard envelope.count >= 34, envelope[0] == envelopeVersion, envelope[1] == 0 else { return nil }
        let value = UInt32(envelope[2]) << 24
            | UInt32(envelope[3]) << 16
            | UInt32(envelope[4]) << 8
            | UInt32(envelope[5])
        guard value >= 1, value <= UInt32(Int32.max) else { return nil }
        return Int(value)
    }

    public static func openAppIconEnvelope(
        envelope: Data,
        expectedKeyEpoch: Int,
        encKey: SymmetricKey,
        aad: Data,
        maximumPlaintextBytes: Int = 131_038
    ) throws -> Data {
        guard appIconEnvelopeKeyEpoch(envelope) == expectedKeyEpoch,
              envelope.count <= 131_072, maximumPlaintextBytes >= 0 else {
            throw SyncCryptoError.invalidEnvelope
        }
        let tagStart = envelope.count - 16
        let box = try AES.GCM.SealedBox(
            nonce: AES.GCM.Nonce(data: envelope.subdata(in: 6..<18)),
            ciphertext: envelope.subdata(in: 18..<tagStart),
            tag: envelope.subdata(in: tagStart..<envelope.count)
        )
        let plaintext = try AES.GCM.open(box, using: encKey, authenticating: aad)
        guard plaintext.count <= maximumPlaintextBytes else { throw SyncCryptoError.invalidEnvelope }
        return plaintext
    }

    public static func zstdCompress(_ input: Data) throws -> Data {
        let capacity = Int(ZSTD_compressBound(input.count))
        var output = Data(count: capacity)
        let written: Int = input.withUnsafeBytes { source in
            output.withUnsafeMutableBytes { destination in
                Int(ZSTD_compress(destination.baseAddress, capacity, source.baseAddress, input.count, 3))
            }
        }
        guard ZSTD_isError(written) == 0 else {
            throw SyncCryptoError.zstdFailure(String(cString: ZSTD_getErrorName(written)))
        }
        output.removeSubrange(written..<output.count)
        return output
    }

    public static func zstdDecompress(_ input: Data, maximumOutputBytes: Int = Int.max) throws -> Data {
        guard maximumOutputBytes >= 0 else { throw SyncCryptoError.invalidZstdFrame }
        let frameSize = input.withUnsafeBytes { bytes in
            ZSTD_getFrameContentSize(bytes.baseAddress, input.count)
        }
        guard frameSize != UInt64.max, frameSize != UInt64.max - 1,
              frameSize <= UInt64(Int.max), frameSize <= UInt64(maximumOutputBytes) else {
            throw SyncCryptoError.invalidZstdFrame
        }
        var output = Data(count: Int(frameSize))
        let expected = output.count
        let written: Int = input.withUnsafeBytes { source in
            output.withUnsafeMutableBytes { destination in
                Int(ZSTD_decompress(destination.baseAddress, expected, source.baseAddress, input.count))
            }
        }
        guard ZSTD_isError(written) == 0, written == output.count else {
            if ZSTD_isError(written) != 0 {
                throw SyncCryptoError.zstdFailure(String(cString: ZSTD_getErrorName(written)))
            }
            throw SyncCryptoError.invalidZstdFrame
        }
        return output
    }

    public static func stableLanPort(deviceId: String) -> UInt16 {
        let digest = Data(SHA256.hash(data: Data("purepaste-port:\(deviceId)".utf8)))
        return 23_000 + (((UInt16(digest[0]) << 8) | UInt16(digest[1])) % 26_001)
    }

    public static func lanHmacSignature(
        method: String,
        pathAndQuery: String,
        timestamp: String,
        deviceId: String,
        spaceId: String,
        keyEpoch: Int,
        lanAuthKey: SymmetricKey
    ) -> String {
        let canonical = [method.uppercased(), pathAndQuery, timestamp, deviceId, spaceId.lowercased(), String(keyEpoch)]
            .joined(separator: "\n")
        return hex(Data(HMAC<SHA256>.authenticationCode(for: Data(canonical.utf8), using: lanAuthKey)))
    }

    // MARK: - UUIDv7 与配对原语

    public static func uuidV7(now: Date = Date()) -> String {
        let milliseconds = UInt64(max(0, floor(now.timeIntervalSince1970 * 1_000)))
        var bytes = [UInt8](randomData(count: 16))
        bytes[0] = UInt8((milliseconds >> 40) & 0xff)
        bytes[1] = UInt8((milliseconds >> 32) & 0xff)
        bytes[2] = UInt8((milliseconds >> 24) & 0xff)
        bytes[3] = UInt8((milliseconds >> 16) & 0xff)
        bytes[4] = UInt8((milliseconds >> 8) & 0xff)
        bytes[5] = UInt8(milliseconds & 0xff)
        bytes[6] = (bytes[6] & 0x0f) | 0x70
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return String(format:
            "%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        )
    }

    public static func isCanonicalUUIDv7(_ value: String) -> Bool {
        guard value == value.lowercased(), value.count == 36, UUID(uuidString: value) != nil else { return false }
        let versionIndex = value.index(value.startIndex, offsetBy: 14)
        let variantIndex = value.index(value.startIndex, offsetBy: 19)
        return value[versionIndex] == "7" && "89ab".contains(value[variantIndex])
    }

    public static func makePairingEphemeral(
        role: PairingRole,
        requestId: String,
        deviceId: String,
        tlsSpkiSHA256: Data
    ) throws -> PairingEphemeral {
        guard tlsSpkiSHA256.count == 32 else { throw SyncCryptoError.invalidPairingMaterial }
        let privateKey = P256.KeyAgreement.PrivateKey()
        let reveal = PairingReveal(
            role: role,
            requestId: requestId,
            deviceId: deviceId,
            publicKey: privateKey.publicKey.x963Representation,
            nonce: randomData(count: 32),
            tlsSpkiSHA256: tlsSpkiSHA256
        )
        return PairingEphemeral(
            privateKey: privateKey,
            reveal: reveal,
            commitment: pairingCommitment(binding: reveal.binding)
        )
    }

    public static func pairingCommitment(binding: String) -> Data {
        var input = Data("purepaste/pair-commit/v2".utf8)
        input.append(0)
        input.append(Data(binding.utf8))
        return Data(SHA256.hash(data: input))
    }

    public static func verifyPairingCommitment(_ commitment: Data, reveal: PairingReveal) -> Bool {
        constantTimeEqual(commitment, pairingCommitment(binding: reveal.binding))
    }

    public static func derivePairingSession(
        localPrivateKey: P256.KeyAgreement.PrivateKey,
        applicant: PairingReveal,
        approver: PairingReveal
    ) throws -> PairingSessionKeys {
        guard applicant.role == .applicant,
              approver.role == .approver,
              applicant.requestId == approver.requestId,
              applicant.nonce.count == 32,
              approver.nonce.count == 32 else {
            throw SyncCryptoError.invalidPairingMaterial
        }
        let remoteData = localPrivateKey.publicKey.x963Representation == applicant.publicKey
            ? approver.publicKey : applicant.publicKey
        let remoteKey = try P256.KeyAgreement.PublicKey(x963Representation: remoteData)
        let shared = try localPrivateKey.sharedSecretFromKeyAgreement(with: remoteKey)
        var transcriptInput = Data("purepaste/pair-transcript/v2".utf8)
        transcriptInput.append(0)
        transcriptInput.append(Data(applicant.binding.utf8))
        transcriptInput.append(0)
        transcriptInput.append(Data(approver.binding.utf8))
        let transcript = Data(SHA256.hash(data: transcriptInput))
        let transcriptHex = hex(transcript)
        var nonceInput = applicant.nonce
        nonceInput.append(approver.nonce)
        let salt = Data(SHA256.hash(data: nonceInput))
        let pairKey = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: Data("purepaste/pair/v2:\(applicant.requestId):\(transcriptHex)".utf8),
            outputByteCount: 32
        )
        let sasMac = Data(HMAC<SHA256>.authenticationCode(
            for: Data("sas:\(transcriptHex)".utf8), using: pairKey
        ))
        let prefix = (UInt32(sasMac[0]) << 24) | (UInt32(sasMac[1]) << 16) |
            (UInt32(sasMac[2]) << 8) | UInt32(sasMac[3])
        return PairingSessionKeys(
            pairKey: pairKey,
            transcriptHashHex: transcriptHex,
            sasCode: String(format: "%06u", prefix % 1_000_000)
        )
    }

    public static func pairingPossessionProof(role: PairingRole, session: PairingSessionKeys) -> Data {
        Data(HMAC<SHA256>.authenticationCode(
            for: Data("possess:\(role.rawValue):\(session.transcriptHashHex)".utf8),
            using: session.pairKey
        ))
    }

    public static func pairingConfirmationProof(
        requestId: String,
        accepted: Bool,
        session: PairingSessionKeys
    ) -> Data {
        Data(HMAC<SHA256>.authenticationCode(
            for: Data("confirm:\(requestId):\(session.transcriptHashHex):\(accepted)".utf8),
            using: session.pairKey
        ))
    }

    // MARK: - 256-bit 图片指纹

    public static func imageFingerprint256(imageData: Data) -> ImageFingerprint256? {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 512
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let width = 17
        let height = 16
        var gray = [UInt8](repeating: 0, count: width * height)
        guard let context = CGContext(
            data: &gray, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        var hashBytes = [UInt8](repeating: 0, count: 32)
        for row in 0..<height {
            var rowBits: UInt16 = 0
            for column in 0..<16 where gray[row * width + column] > gray[row * width + column + 1] {
                rowBits |= UInt16(1) << UInt16(15 - column)
            }
            hashBytes[row * 2] = UInt8(rowBits >> 8)
            hashBytes[row * 2 + 1] = UInt8(rowBits & 0xff)
        }
        return ImageFingerprint256(hashHex: hex(Data(hashBytes)), grayscale: gray)
    }

    public static func computeDHash(imageData: Data) -> String? {
        imageFingerprint256(imageData: imageData)?.hashHex
    }

    public static func hammingDistance(_ hexA: String, _ hexB: String) -> Int {
        guard let a = dataFromHex(hexA), let b = dataFromHex(hexB), a.count == 32, b.count == 32 else {
            return Int.max
        }
        return zip(a, b).reduce(0) { $0 + ($1.0 ^ $1.1).nonzeroBitCount }
    }

    public static func normalizedGrayMAE(_ lhs: [UInt8], _ rhs: [UInt8]) -> Double {
        guard lhs.count == 272, rhs.count == 272 else { return .infinity }
        let total = zip(lhs, rhs).reduce(0) { partial, pair in
            partial + abs(Int(pair.0) - Int(pair.1))
        }
        return Double(total) / (272.0 * 255.0)
    }

    // MARK: - Keychain

    public static func groupKeyAccount(spaceId: String, keyEpoch: Int) -> String {
        "space:\(spaceId.lowercased()):epoch:\(keyEpoch):group-key"
    }

    public static func hubTokenAccount(spaceId: String, keyEpoch: Int) -> String {
        "space:\(spaceId.lowercased()):epoch:\(keyEpoch):hub-token"
    }

    public static func saveGroupKey(_ data: Data, spaceId: String, keyEpoch: Int) throws {
        guard data.count == 32, keyEpoch >= 1 else { throw SyncCryptoError.invalidGroupKey }
        try saveSecret(account: groupKeyAccount(spaceId: spaceId, keyEpoch: keyEpoch), data: data)
    }

    public static func loadGroupKey(spaceId: String, keyEpoch: Int) -> Data? {
        loadSecret(account: groupKeyAccount(spaceId: spaceId, keyEpoch: keyEpoch))
    }

    public static func saveHubToken(_ token: String, spaceId: String, keyEpoch: Int) throws {
        try saveSecret(account: hubTokenAccount(spaceId: spaceId, keyEpoch: keyEpoch), data: Data(token.utf8))
    }

    public static func loadHubToken(spaceId: String, keyEpoch: Int) -> String? {
        loadSecret(account: hubTokenAccount(spaceId: spaceId, keyEpoch: keyEpoch))
            .flatMap { String(data: $0, encoding: .utf8) }
    }

    /// 审批端 60 秒配对会话只以二次密封后的密文保存在本机 Keychain；request_id 同时绑定 account 与 AAD。
    public static func saveApproverPairingState(_ plaintext: Data, deviceId: String, requestId: String) throws {
        let device = deviceId.lowercased(), request = requestId.lowercased()
        guard UUID(uuidString: device) != nil, UUID(uuidString: request) != nil else {
            throw SyncCryptoError.invalidPairingMaterial
        }
        let wrapKey = try loadOrCreatePairingStateWrapKey(deviceId: device)
        let aad = pairingStateAAD(deviceId: device, requestId: request)
        let sealed = try sealEnvelope(plaintext: plaintext, encKey: SymmetricKey(data: wrapKey), aad: aad)
        try saveSecret(account: approverPairingStateAccount(deviceId: device, requestId: request), data: sealed)
    }

    public static func loadApproverPairingState(deviceId: String, requestId: String) throws -> Data? {
        let device = deviceId.lowercased(), request = requestId.lowercased()
        guard UUID(uuidString: device) != nil, UUID(uuidString: request) != nil else {
            throw SyncCryptoError.invalidPairingMaterial
        }
        guard let sealed = try loadSecretThrowing(
            account: approverPairingStateAccount(deviceId: device, requestId: request)
        ) else { return nil }
        guard let wrapKey = try loadSecretThrowing(account: pairingStateWrapKeyAccount(deviceId: device)),
              wrapKey.count == 32 else { throw SyncCryptoError.invalidPairingMaterial }
        let aad = pairingStateAAD(deviceId: device, requestId: request)
        return try openEnvelope(
            envelope: sealed, encKey: SymmetricKey(data: wrapKey), aadBuilder: { _ in aad }
        ).0
    }

    public static func deleteApproverPairingState(deviceId: String, requestId: String) throws {
        let device = deviceId.lowercased(), request = requestId.lowercased()
        guard UUID(uuidString: device) != nil, UUID(uuidString: request) != nil else {
            throw SyncCryptoError.invalidPairingMaterial
        }
        try deleteSecret(account: approverPairingStateAccount(deviceId: device, requestId: request))
    }

    public static func approverPairingStateRequestIds(deviceId: String) throws -> [String] {
        let device = deviceId.lowercased()
        guard UUID(uuidString: device) != nil else { throw SyncCryptoError.invalidPairingMaterial }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw SyncCryptoError.keychainError(status) }
        let prefix = "device:\(device):pairing-approver:", suffix = ":v2"
        let rows = result as? [[String: Any]] ?? []
        return rows.compactMap { row in
            guard let account = row[kSecAttrAccount as String] as? String,
                  account.hasPrefix(prefix), account.hasSuffix(suffix) else { return nil }
            let start = account.index(account.startIndex, offsetBy: prefix.count)
            let end = account.index(account.endIndex, offsetBy: -suffix.count)
            let request = String(account[start..<end])
            return UUID(uuidString: request) == nil ? nil : request
        }
    }

    public static func loadOrCreateDeviceIdentityPrivateKey(deviceId: String) throws -> SecKey {
        let tag = Data("com.purepaste.app.device-identity:\(deviceId.lowercased())".utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: tag,
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecReturnRef as String: true
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let key = result as! SecKey? { return key }
        guard status == errSecItemNotFound else { throw SyncCryptoError.keychainError(status) }
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecPrivateKeyAttrs as String: [
                kSecAttrIsPermanent as String: true,
                kSecAttrApplicationTag as String: tag,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            ]
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            if let error { throw error.takeRetainedValue() }
            throw SyncCryptoError.invalidPairingMaterial
        }
        return key
    }

    /// 设备级 P-256 身份首次使用时生成自签叶证书；后续读取必须复核证书公钥与 Keychain 私钥一致。
    public static func loadOrCreateDeviceIdentity(deviceId: String) throws -> DeviceIdentity {
        let privateKey = try loadOrCreateDeviceIdentityPrivateKey(deviceId: deviceId)
        if let certificate = loadDeviceCertificate(deviceId: deviceId),
           certificatePublicKeyMatches(certificate, privateKey: privateKey) {
            try saveDeviceCertificate(SecCertificateCopyData(certificate) as Data, deviceId: deviceId)
            return .init(privateKey: privateKey, certificate: certificate)
        }

        let certificateKey = try Certificate.PrivateKey(privateKey)
        let subject = try DistinguishedName {
            CommonName("PurePaste Device \(deviceId.lowercased())")
            OrganizationName("PurePaste")
        }
        let now = Date()
        let certificate = try Certificate(
            version: .v3,
            serialNumber: .init(),
            publicKey: certificateKey.publicKey,
            notValidBefore: now.addingTimeInterval(-300),
            notValidAfter: now.addingTimeInterval(10 * 365 * 24 * 60 * 60),
            issuer: subject,
            subject: subject,
            signatureAlgorithm: .ecdsaWithSHA256,
            extensions: Certificate.Extensions {
                Critical(BasicConstraints.notCertificateAuthority)
                Critical(KeyUsage(digitalSignature: true, keyAgreement: true))
            },
            issuerPrivateKey: certificateKey
        )
        let securityCertificate = try SecCertificate.makeWithCertificate(certificate)
        guard certificatePublicKeyMatches(securityCertificate, privateKey: privateKey) else {
            throw SyncCryptoError.invalidPairingMaterial
        }
        try saveDeviceCertificate(SecCertificateCopyData(securityCertificate) as Data, deviceId: deviceId)
        return .init(privateKey: privateKey, certificate: securityCertificate)
    }

    /// P-256 SubjectPublicKeyInfo DER 固定为算法标识 + SEC1 未压缩点；pin 不能对裸点或整张证书取摘要。
    public static func certificateSPKISHA256(_ certificate: SecCertificate) throws -> Data {
        guard let publicKey = SecCertificateCopyKey(certificate),
              let point = externalKeyBytes(publicKey), point.count == 65, point.first == 0x04 else {
            throw SyncCryptoError.invalidPairingMaterial
        }
        let p256SPKIPrefix = Data([
            0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01,
            0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00
        ])
        return Data(SHA256.hash(data: p256SPKIPrefix + point))
    }

    public static func certificateSPKIPin(_ certificate: SecCertificate) throws -> String {
        base64UrlEncode(try certificateSPKISHA256(certificate))
    }

    /// Network.framework 需要 SecIdentity。私钥已持久化在 Keychain，系统据证书公钥定位同一私钥。
    public static func securityIdentity(_ identity: DeviceIdentity) throws -> SecIdentity {
        var result: SecIdentity?
        let status = SecIdentityCreateWithCertificate(nil, identity.certificate, &result)
        guard status == errSecSuccess, let result else { throw SyncCryptoError.keychainError(status) }
        return result
    }

    private static func certificatePublicKeyMatches(_ certificate: SecCertificate, privateKey: SecKey) -> Bool {
        guard let certificatePublicKey = SecCertificateCopyKey(certificate),
              let privatePublicKey = SecKeyCopyPublicKey(privateKey),
              let certificateBytes = externalKeyBytes(certificatePublicKey),
              let privateBytes = externalKeyBytes(privatePublicKey) else { return false }
        return certificateBytes == privateBytes
    }

    private static func externalKeyBytes(_ key: SecKey) -> Data? {
        var error: Unmanaged<CFError>?
        return SecKeyCopyExternalRepresentation(key, &error) as Data?
    }

    public static func saveDeviceCertificate(_ der: Data, deviceId: String) throws {
        try saveSecret(account: "device:\(deviceId.lowercased()):tls-certificate", data: der)
        let label = "PurePaste TLS \(deviceId.lowercased())"
        let query: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecAttrLabel as String: label
        ]
        SecItemDelete(query as CFDictionary)
        var attributes = query
        attributes[kSecValueData as String] = der
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess || status == errSecDuplicateItem else {
            throw SyncCryptoError.keychainError(status)
        }
    }

    public static func loadDeviceCertificate(deviceId: String) -> SecCertificate? {
        guard let der = loadSecret(account: "device:\(deviceId.lowercased()):tls-certificate") else { return nil }
        return SecCertificateCreateWithData(nil, der as CFData)
    }

    public static func saveSecret(account: String, data: Data) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account
        ]
        let update: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw SyncCryptoError.keychainError(status) }
        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = SecItemAdd(attributes as CFDictionary, nil)
        guard addStatus == errSecSuccess else { throw SyncCryptoError.keychainError(addStatus) }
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
        return SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess ? result as? Data : nil
    }

    private static func loadOrCreatePairingStateWrapKey(deviceId: String) throws -> Data {
        let account = pairingStateWrapKeyAccount(deviceId: deviceId)
        if let existing = try loadSecretThrowing(account: account) {
            guard existing.count == 32 else { throw SyncCryptoError.invalidPairingMaterial }
            return existing
        }
        let key = randomData(count: 32)
        try saveSecret(account: account, data: key)
        return key
    }

    private static func pairingStateWrapKeyAccount(deviceId: String) -> String {
        "device:\(deviceId):pairing-state-wrap-key:v2"
    }

    private static func approverPairingStateAccount(deviceId: String, requestId: String) -> String {
        "device:\(deviceId):pairing-approver:\(requestId):v2"
    }

    private static func pairingStateAAD(deviceId: String, requestId: String) -> Data {
        Data("purepaste/pairing-state/v2\n\(deviceId)\n\(requestId)".utf8)
    }

    private static func loadSecretThrowing(account: String) throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw SyncCryptoError.keychainError(status)
        }
        return data
    }

    private static func deleteSecret(account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw SyncCryptoError.keychainError(status)
        }
    }

    public static func sha256Hex(_ data: Data) -> String { hex(Data(SHA256.hash(data: data))) }

    public static func secureCompare(_ lhs: Data, _ rhs: Data) -> Bool { constantTimeEqual(lhs, rhs) }

    public static func base64UrlEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func base64UrlDecode(_ value: String) -> Data? {
        var base64 = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        return Data(base64Encoded: base64)
    }

    /// 协议字段使用的规范 Base64URL：只接受 URL 字母表且禁止 `=` 填充与宽松 Base64 字符。
    public static func strictBase64UrlDecode(_ value: String) -> Data? {
        guard !value.isEmpty, !value.contains("="), !value.contains("+"), !value.contains("/"),
              value.utf8.allSatisfy({ byte in
                  (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122)
                      || (byte >= 48 && byte <= 57) || byte == 45 || byte == 95
              }), value.count % 4 != 1,
              let decoded = base64UrlDecode(value), base64UrlEncode(decoded) == value else { return nil }
        return decoded
    }

    private static func randomData(count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        precondition(SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess)
        return Data(bytes)
    }

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private static func dataFromHex(_ value: String) -> Data? {
        guard value.count.isMultiple(of: 2) else { return nil }
        var result = Data(capacity: value.count / 2)
        var index = value.startIndex
        while index < value.endIndex {
            let next = value.index(index, offsetBy: 2)
            guard let byte = UInt8(value[index..<next], radix: 16) else { return nil }
            result.append(byte)
            index = next
        }
        return result
    }

    private static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return zip(lhs, rhs).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}
