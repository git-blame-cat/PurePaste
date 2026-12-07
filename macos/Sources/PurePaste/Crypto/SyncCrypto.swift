import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO
import IOKit
import Security
import libzstd

public struct DerivedKeys: Sendable {
    public let encKey: SymmetricKey
    public let lanAuthKey: SymmetricKey
    public let blobIdKey: SymmetricKey
    public let itemKeySecret: SymmetricKey
    public let spaceId: String
    public let keyEpoch: Int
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
            "3", role.rawValue, requestId, deviceId,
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

public struct DeviceIdentity: Sendable {
    public let privateKeyDER: Data
    public let certificateDER: Data
    public let spkiSHA256: Data

    public var spkiPin: String {
        SyncCrypto.base64UrlEncode(spkiSHA256)
    }
}

public enum SyncCryptoError: Error {
    case invalidEnvelope
    case invalidFlags
    case invalidGroupKey
    case invalidSpace
    case invalidPairingMaterial
    case invalidZstdFrame
    case zstdFailure(String)
    case secretStorageFailure(String)
}

/// Protocol Suite v3 密码学原语与本机硬件绑定 AES-256-GCM 密文库（vault.enc）。
public enum SyncCrypto {
    public static let syncKeyNamespace = "6f8c2a1d-9b4e-4c7a-8d3f-2e5b1a9c0d4e"
    private static let envelopeVersion: UInt8 = 0x01
    private static let compressionFlag: UInt8 = 0x01
    private static let legacyKeychainService = "com.purepaste.app.secrets"
    private static let vaultMagic = Data("PPV1".utf8)

    public static func generateGroupKey() -> Data {
        randomData(count: 32)
    }

    // MARK: - 确定性 content_hash 与 UUIDv5 sync_key

    public static func textContentHash(_ plainText: String) -> String {
        sha256Hex(Data("text:\(plainText)".utf8))
    }

    public static func textSyncKey(contentHash: String) -> String {
        uuidV5(namespace: syncKeyNamespace, name: "text:\(contentHash.lowercased())")
    }

    public static func textSyncKey(plainText: String) -> String {
        textSyncKey(contentHash: textContentHash(plainText))
    }

    public static func imageSyncKey(contentHash: String) -> String {
        uuidV5(namespace: syncKeyNamespace, name: "image:\(contentHash.lowercased())")
    }

    public static func spaceSyncKey(spaceId: String) -> String {
        uuidV5(namespace: syncKeyNamespace, name: "space:\(spaceId.lowercased())")
    }

    public static func filesTreeContentHash(entries: [(isDir: Bool, relPath: String, fileSHA256: String)]) -> String {
        let sorted = entries.sorted { lhs, rhs in
            lhs.relPath.utf8.lexicographicallyPrecedes(rhs.relPath.utf8)
        }
        var canonical = "files-tree-v3\n"
        for entry in sorted {
            let kindFlag = entry.isDir ? "D" : "F"
            let hashPart = entry.isDir ? "" : entry.fileSHA256.lowercased()
            canonical.append("\(kindFlag)\t\(entry.relPath)\t\(hashPart)\n")
        }
        return sha256Hex(Data(canonical.utf8))
    }

    public static func filesSyncKey(contentHash: String) -> String {
        uuidV5(namespace: syncKeyNamespace, name: "files:\(contentHash.lowercased())")
    }

    public static func uuidV5(namespace: String = syncKeyNamespace, name: String) -> String {
        let cleanNS = namespace.replacingOccurrences(of: "-", with: "").lowercased()
        let nsBytes = dataFromHex(cleanNS) ?? Data(repeating: 0, count: 16)
        var input = Data(capacity: 16 + name.utf8.count)
        input.append(nsBytes)
        input.append(Data(name.utf8))
        var bytes = Array(Data(Insecure.SHA1.hash(data: input)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x50
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return String(format:
            "%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        )
    }

    // MARK: - HKDF 派生、匿名键与确定性 Chunk Nonce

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
            itemKeySecret: derive("purepaste/item-key/v3:"),
            spaceId: normalizedSpaceId,
            keyEpoch: keyEpoch
        )
    }

    public static func itemKey(syncKey: String, itemKeySecret: SymmetricKey) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(syncKey.utf8), using: itemKeySecret)
        return base64UrlEncode(Data(mac))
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

    public static func deterministicChunkNonce(
        encKey: SymmetricKey,
        blobIdHex: String,
        spaceId: String,
        keyEpoch: Int,
        chunkIndex: Int,
        chunkCount: Int
    ) throws -> Data {
        guard let salt = dataFromHex(blobIdHex.lowercased()), salt.count == 32 else {
            throw SyncCryptoError.invalidPairingMaterial
        }
        let info = "purepaste/blob-chunk-nonce/v3:\(spaceId.lowercased()):\(keyEpoch):\(blobIdHex.lowercased()):\(chunkIndex):\(chunkCount)"
        let derived = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: encKey,
            salt: salt,
            info: Data(info.utf8),
            outputByteCount: 12
        )
        return derived.withUnsafeBytes { Data($0) }
    }

    // MARK: - Protocol Suite v3 AAD 构造器

    public static func itemSnapshotAAD(
        spaceId: String,
        keyEpoch: Int,
        itemKey: String,
        entityKind: String,
        deleted: Bool,
        protected: Bool,
        flags: UInt8
    ) -> Data {
        let str = [
            "purepaste-item-aad-v3",
            "3",
            "1",
            spaceId.lowercased(),
            String(keyEpoch),
            itemKey,
            entityKind,
            deleted ? "1" : "0",
            protected ? "1" : "0",
            String(envelopeVersion),
            String(flags)
        ].joined(separator: "\n")
        return Data(str.utf8)
    }

    public static func blobChunkAAD(
        spaceId: String,
        keyEpoch: Int,
        blobId: String,
        chunkIndex: Int,
        chunkCount: Int,
        flags: UInt8
    ) -> Data {
        let str = [
            "purepaste-blob-aad-v3",
            "3",
            "1",
            spaceId.lowercased(),
            String(keyEpoch),
            blobId.lowercased(),
            String(chunkIndex),
            String(chunkCount),
            String(envelopeVersion),
            String(flags)
        ].joined(separator: "\n")
        return Data(str.utf8)
    }

    public static func keyRotateAAD(
        spaceId: String,
        fromEpoch: Int,
        toEpoch: Int,
        rotationId: String,
        senderDeviceId: String,
        createdAt: String,
        flags: UInt8 = 0
    ) -> Data {
        let str = [
            "purepaste-key-rotate-aad-v3",
            "3",
            "1",
            spaceId.lowercased(),
            String(fromEpoch),
            String(toEpoch),
            rotationId.lowercased(),
            senderDeviceId.lowercased(),
            createdAt,
            String(envelopeVersion),
            String(flags)
        ].joined(separator: "\n")
        return Data(str.utf8)
    }

    public static func pairingBootstrapAAD(requestId: String, transcriptHashHex: String) -> Data {
        Data("pair:3:\(requestId):\(transcriptHashHex):bootstrap".utf8)
    }

    // MARK: - AES-256-GCM 统一二进制封包

    /// version(1B)=0x01 | flags(1B: bit0=Zstd) | nonce(12B) | ciphertext | tag(16B)。
    public static func sealEnvelope(
        plaintext: Data,
        encKey: SymmetricKey,
        aad: Data,
        flags: UInt8 = 0,
        nonceData: Data? = nil
    ) throws -> Data {
        guard flags & ~compressionFlag == 0 else { throw SyncCryptoError.invalidFlags }
        let payload = flags & compressionFlag == 0 ? plaintext : try zstdCompress(plaintext)
        return try sealPreparedPayload(payload, flags: flags, encKey: encKey, aad: aad, nonceData: nonceData)
    }

    public static func sealEnvelopeAutoCompress(
        plaintext: Data,
        encKey: SymmetricKey,
        allowCompress: Bool,
        nonceData: Data? = nil,
        aadBuilder: (UInt8) -> Data
    ) throws -> Data {
        if allowCompress, plaintext.count >= 1024,
           let compressed = try? zstdCompress(plaintext),
           compressed.count < plaintext.count {
            return try sealPreparedPayload(
                compressed, flags: compressionFlag, encKey: encKey, aad: aadBuilder(compressionFlag), nonceData: nonceData
            )
        }
        return try sealPreparedPayload(plaintext, flags: 0, encKey: encKey, aad: aadBuilder(0), nonceData: nonceData)
    }

    private static func sealPreparedPayload(
        _ payload: Data,
        flags: UInt8,
        encKey: SymmetricKey,
        aad: Data,
        nonceData: Data? = nil
    ) throws -> Data {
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
        guard !input.isEmpty, maximumOutputBytes >= 0 else { throw SyncCryptoError.invalidZstdFrame }
        let frameSize = input.withUnsafeBytes { bytes in
            ZSTD_getFrameContentSize(bytes.baseAddress, input.count)
        }
        // ZSTD_CONTENTSIZE_ERROR = UInt64.max - 1，直接拒绝损坏帧；
        // ZSTD_CONTENTSIZE_UNKNOWN = UInt64.max 时走有界流式解压，兼容跨端流式 Zstd 帧。
        guard frameSize != UInt64.max - 1 else { throw SyncCryptoError.invalidZstdFrame }
        if frameSize != UInt64.max {
            guard frameSize <= UInt64(Int.max), frameSize <= UInt64(maximumOutputBytes) else {
                throw SyncCryptoError.invalidZstdFrame
            }
        }

        guard let dstream = ZSTD_createDStream() else {
            throw SyncCryptoError.zstdFailure("alloc_dstream_failed")
        }
        defer { _ = ZSTD_freeDStream(dstream) }

        let initRet = ZSTD_initDStream(dstream)
        guard ZSTD_isError(initRet) == 0 else {
            throw SyncCryptoError.zstdFailure(String(cString: ZSTD_getErrorName(initRet)))
        }

        var output = Data()
        if frameSize != UInt64.max {
            output.reserveCapacity(min(Int(frameSize), 1_048_576))
        }
        var chunk = [UInt8](repeating: 0, count: 65_536)
        var lastRet: Int = 1

        try input.withUnsafeBytes { rawSrc in
            var inBuf = ZSTD_inBuffer(src: rawSrc.baseAddress, size: input.count, pos: 0)
            while true {
                var produced = 0
                let ret: Int = chunk.withUnsafeMutableBytes { rawDst in
                    var outBuf = ZSTD_outBuffer(dst: rawDst.baseAddress, size: rawDst.count, pos: 0)
                    let r = ZSTD_decompressStream(dstream, &outBuf, &inBuf)
                    produced = outBuf.pos
                    return r
                }
                guard ZSTD_isError(ret) == 0 else {
                    throw SyncCryptoError.zstdFailure(String(cString: ZSTD_getErrorName(ret)))
                }
                if produced > 0 {
                    guard output.count <= maximumOutputBytes - produced else {
                        throw SyncCryptoError.invalidZstdFrame
                    }
                    output.append(contentsOf: chunk[0..<produced])
                }
                lastRet = ret
                if ret == 0 && inBuf.pos == inBuf.size {
                    break
                }
                if produced == 0 && inBuf.pos == inBuf.size {
                    throw SyncCryptoError.invalidZstdFrame
                }
            }
        }

        guard lastRet == 0 else { throw SyncCryptoError.invalidZstdFrame }
        return output
    }

    public static func stableLanPort(deviceId: String) -> UInt16 {
        let digest = Data(SHA256.hash(data: Data("purepaste-port:\(deviceId.lowercased())".utf8)))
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
        let canonical = [method.uppercased(), pathAndQuery, timestamp, deviceId.lowercased(), spaceId.lowercased(), String(keyEpoch)]
            .joined(separator: "\n")
        return hex(Data(HMAC<SHA256>.authenticationCode(for: Data(canonical.utf8), using: lanAuthKey)))
    }

    // MARK: - UUIDv7 与配对原语（Protocol Suite v3）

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

    public static func isCanonicalUUID(_ value: String) -> Bool {
        value == value.lowercased() && value.count == 36 && UUID(uuidString: value) != nil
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
        var input = Data("purepaste/pair-commit/v3".utf8)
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
        var transcriptInput = Data("purepaste/pair-transcript/v3".utf8)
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
            sharedInfo: Data("purepaste/pair/v3:\(applicant.requestId):\(transcriptHex)".utf8),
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
        // 统一预填充白底（255）再绘制，确保透明 PNG 在 macOS / Windows DIB / Android 下灰度一致
        var gray = [UInt8](repeating: 255, count: width * height)
        guard let context = CGContext(
            data: &gray, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        context.setFillColor(gray: 1.0, alpha: 1.0)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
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

    // MARK: - macOS 本机硬件绑定 AES-256-GCM 密文库（vault.enc 0600，升级永久 0 弹窗 + 存量 Keychain 一次性迁出）

    private final class SecretVaultState: @unchecked Sendable {
        let lock = NSLock()
        var loaded = false
        var cache: [String: Data] = [:]
    }

    private static let vaultState = SecretVaultState()
    private static let legacyVaultKeychainAccount = "vault-v3"

    private static var testSecretsOverrideDir: URL? {
        guard let override = ProcessInfo.processInfo.environment["PUREPASTE_SECRETS_DIR"],
              !override.isEmpty else { return nil }
        return URL(fileURLWithPath: override, isDirectory: true)
    }

    private static func purePasteSupportDirectory() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("PurePaste", isDirectory: true)
    }

    private static func vaultFileURL() -> URL {
        purePasteSupportDirectory().appendingPathComponent("vault.enc")
    }

    private static func legacySecretsDirectory() -> URL {
        purePasteSupportDirectory().appendingPathComponent("secrets", isDirectory: true)
    }

    private static func fileSecretURL(dir: URL, account: String) -> URL {
        dir.appendingPathComponent("\(sha256Hex(Data(account.utf8))).bin")
    }

    /// 读取 macOS 主板硬件 IOPlatformUUID，用于派生本机绑定的密文库加密密钥。
    private static func hardwarePlatformUUID() -> String {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        if service != 0 {
            defer { IOObjectRelease(service) }
            if let prop = IORegistryEntryCreateCFProperty(service, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String,
               !prop.isEmpty {
                return prop
            }
        }
        return "purepaste-macos-fallback:\(NSUserName())"
    }

    private static func deriveVaultKey(platformUUID: String, salt: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: Data(platformUUID.utf8)),
            salt: salt,
            info: Data("purepaste/macos-vault/v1".utf8),
            outputByteCount: 32
        )
    }

    private static func readVaultFileUnlocked() -> [String: Data]? {
        let url = vaultFileURL()
        guard let raw = try? Data(contentsOf: url),
              raw.count > vaultMagic.count + 16 + 28,
              raw.prefix(vaultMagic.count) == vaultMagic else {
            return nil
        }
        let salt = raw.subdata(in: vaultMagic.count..<(vaultMagic.count + 16))
        let combined = raw.subdata(in: (vaultMagic.count + 16)..<raw.count)
        let uuid = hardwarePlatformUUID()
        let key = deriveVaultKey(platformUUID: uuid, salt: salt)
        let aad = Data("purepaste/macos-vault/v1:\(uuid)".utf8)
        guard let box = try? AES.GCM.SealedBox(combined: combined),
              let plain = try? AES.GCM.open(box, using: key, authenticating: aad),
              let decoded = try? JSONDecoder().decode([String: String].self, from: plain) else {
            return nil
        }
        var out: [String: Data] = [:]
        for (k, b64) in decoded {
            if let data = Data(base64Encoded: b64) { out[k] = data }
        }
        return out
    }

    private static func persistVaultUnlocked() throws {
        let dir = purePasteSupportDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var encodedMap: [String: String] = [:]
        for (k, v) in vaultState.cache {
            encodedMap[k] = v.base64EncodedString()
        }
        let plain = try JSONEncoder().encode(encodedMap)
        let salt = randomData(count: 16)
        let uuid = hardwarePlatformUUID()
        let key = deriveVaultKey(platformUUID: uuid, salt: salt)
        let aad = Data("purepaste/macos-vault/v1:\(uuid)".utf8)
        let sealed = try AES.GCM.seal(plain, using: key, authenticating: aad)
        guard let combined = sealed.combined else {
            throw SyncCryptoError.secretStorageFailure("密文库封包失败")
        }
        var out = Data(capacity: vaultMagic.count + salt.count + combined.count)
        out.append(vaultMagic)
        out.append(salt)
        out.append(combined)
        let url = vaultFileURL()
        try out.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func readLegacyKeychain(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: legacyKeychainService,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return data
    }

    private static func deleteLegacyKeychain(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: legacyKeychainService,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }

    private static func ensureVaultLoadedUnlocked() {
        guard !vaultState.loaded else { return }
        vaultState.loaded = true
        if let existing = readVaultFileUnlocked() {
            vaultState.cache = existing
            return
        }
        // 首次从旧 Keychain vault-v3 一次性迁出到本机硬件绑定 vault.enc，迁完即删旧 Keychain 项，以后永不再触碰钥匙串
        if let raw = readLegacyKeychain(account: legacyVaultKeychainAccount),
           let decoded = try? JSONDecoder().decode([String: String].self, from: raw) {
            for (k, b64) in decoded {
                if let data = Data(base64Encoded: b64) {
                    vaultState.cache[k] = data
                }
            }
            if !vaultState.cache.isEmpty, (try? persistVaultUnlocked()) != nil {
                deleteLegacyKeychain(account: legacyVaultKeychainAccount)
            }
        }
    }

    public static func saveSecret(account: String, data: Data) throws {
        try vaultState.lock.withLock {
            if let testDir = testSecretsOverrideDir {
                try FileManager.default.createDirectory(at: testDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let url = fileSecretURL(dir: testDir, account: account)
                try data.write(to: url, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                return
            }
            ensureVaultLoadedUnlocked()
            vaultState.cache[account] = data
            try persistVaultUnlocked()
            let legacyURL = fileSecretURL(dir: legacySecretsDirectory(), account: account)
            if FileManager.default.fileExists(atPath: legacyURL.path) {
                try? FileManager.default.removeItem(at: legacyURL)
            }
        }
    }

    public static func loadSecret(account: String) -> Data? {
        vaultState.lock.withLock {
            if let testDir = testSecretsOverrideDir {
                let url = fileSecretURL(dir: testDir, account: account)
                return try? Data(contentsOf: url)
            }
            ensureVaultLoadedUnlocked()
            if let cached = vaultState.cache[account] {
                return cached
            }
            let legacyURL = fileSecretURL(dir: legacySecretsDirectory(), account: account)
            guard FileManager.default.fileExists(atPath: legacyURL.path),
                  let legacyData = try? Data(contentsOf: legacyURL) else {
                return nil
            }
            vaultState.cache[account] = legacyData
            if (try? persistVaultUnlocked()) != nil {
                try? FileManager.default.removeItem(at: legacyURL)
            }
            return legacyData
        }
    }

    public static func deleteSecret(account: String) {
        vaultState.lock.withLock {
            if let testDir = testSecretsOverrideDir {
                try? FileManager.default.removeItem(at: fileSecretURL(dir: testDir, account: account))
                return
            }
            ensureVaultLoadedUnlocked()
            if vaultState.cache.removeValue(forKey: account) != nil {
                try? persistVaultUnlocked()
            }
            try? FileManager.default.removeItem(at: fileSecretURL(dir: legacySecretsDirectory(), account: account))
        }
    }

    /// 退出空间时清理该空间所有历史 epoch 的 group_key 与 hub_token，避免旧代次密钥长期残留。
    public static func deleteAllSpaceSecrets(spaceId: String) {
        let prefix = "space:\(spaceId.lowercased()):epoch:"
        vaultState.lock.withLock {
            if let testDir = testSecretsOverrideDir {
                if let files = try? FileManager.default.contentsOfDirectory(at: testDir, includingPropertiesForKeys: nil) {
                    for f in files where f.lastPathComponent.hasPrefix(prefix.replacingOccurrences(of: ":", with: "_")) {
                        try? FileManager.default.removeItem(at: f)
                    }
                }
                return
            }
            ensureVaultLoadedUnlocked()
            let matchingKeys = vaultState.cache.keys.filter { $0.hasPrefix(prefix) }
            if !matchingKeys.isEmpty {
                for key in matchingKeys { vaultState.cache.removeValue(forKey: key) }
                try? persistVaultUnlocked()
            }
        }
    }

    public static func normalizedTextContentHash(_ text: String) -> String {
        let lf = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        return textContentHash(lf)
    }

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

    public static func deleteGroupKey(spaceId: String, keyEpoch: Int) {
        deleteSecret(account: groupKeyAccount(spaceId: spaceId, keyEpoch: keyEpoch))
    }

    public static func saveHubToken(_ token: String, spaceId: String, keyEpoch: Int) throws {
        try saveSecret(account: hubTokenAccount(spaceId: spaceId, keyEpoch: keyEpoch), data: Data(token.utf8))
    }

    public static func loadHubToken(spaceId: String, keyEpoch: Int) -> String? {
        loadSecret(account: hubTokenAccount(spaceId: spaceId, keyEpoch: keyEpoch))
            .flatMap { String(data: $0, encoding: .utf8) }
    }

    public static func deleteHubToken(spaceId: String, keyEpoch: Int) {
        deleteSecret(account: hubTokenAccount(spaceId: spaceId, keyEpoch: keyEpoch))
    }

    public static func loadOrCreateDeviceIdentity(deviceId: String) throws -> DeviceIdentity {
        let normalizedId = deviceId.lowercased()
        let keyAccount = "device:\(normalizedId):tls-private-key-pkcs8"
        let certAccount = "device:\(normalizedId):tls-certificate-der"

        let privateKey: P256.Signing.PrivateKey
        if let savedKeyDER = loadSecret(account: keyAccount),
           let parsed = try? P256.Signing.PrivateKey(derRepresentation: savedKeyDER) {
            privateKey = parsed
        } else {
            privateKey = P256.Signing.PrivateKey()
            try saveSecret(account: keyAccount, data: privateKey.derRepresentation)
        }

        let expectedSPKI = privateKey.publicKey.derRepresentation
        if let savedCertDER = loadSecret(account: certAccount),
           let savedSPKI = try? extractSPKI(fromCertificateDER: savedCertDER),
           savedSPKI == expectedSPKI {
            return DeviceIdentity(
                privateKeyDER: privateKey.derRepresentation,
                certificateDER: savedCertDER,
                spkiSHA256: Data(SHA256.hash(data: savedSPKI))
            )
        }

        let now = Date()
        let certDER = try buildSelfSignedP256CertificateDER(
            privateKey: privateKey,
            commonName: "PurePaste Device \(normalizedId)",
            organization: "PurePaste",
            notBefore: now.addingTimeInterval(-300),
            notAfter: now.addingTimeInterval(10 * 365 * 24 * 60 * 60)
        )
        let spki = Data(SHA256.hash(data: expectedSPKI))
        try saveSecret(account: certAccount, data: certDER)
        return DeviceIdentity(
            privateKeyDER: privateKey.derRepresentation,
            certificateDER: certDER,
            spkiSHA256: spki
        )
    }

    /// 将内存中的 DeviceIdentity 直接转为 SecIdentity（使用 macOS 26 公开 API SecIdentityCreate，零 Keychain 读写、零升级弹窗）。
    public static func makeSecIdentity(from identity: DeviceIdentity) throws -> SecIdentity {
        let p256Key = try P256.Signing.PrivateKey(derRepresentation: identity.privateKeyDER)
        let keyAttrs: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate,
            kSecAttrKeySizeInBits: 256
        ]
        var keyErr: Unmanaged<CFError>?
        guard let secKey = SecKeyCreateWithData(p256Key.x963Representation as CFData, keyAttrs as CFDictionary, &keyErr) else {
            throw ProtocolV3Error.invalidRecord("sec_key_create_failed: \(keyErr?.takeRetainedValue().localizedDescription ?? "unknown")")
        }
        guard let secCert = SecCertificateCreateWithData(nil, identity.certificateDER as CFData) else {
            throw ProtocolV3Error.invalidRecord("sec_cert_create_failed")
        }
        guard let secIdentity = SecIdentityCreate(nil, secCert, secKey) else {
            throw ProtocolV3Error.invalidRecord("sec_identity_create_failed")
        }
        return secIdentity
    }

    public static func certificateSPKISHA256(derBytes: [UInt8]) throws -> Data {
        let spki = try extractSPKI(fromCertificateDER: Data(derBytes))
        return Data(SHA256.hash(data: spki))
    }

    public static func certificateSPKIPin(derBytes: [UInt8]) throws -> String {
        base64UrlEncode(try certificateSPKISHA256(derBytes: derBytes))
    }

    // MARK: - 纯 Swift ASN.1 DER X.509 v3 自签证书签发与 SPKI 提取（零第三方 BoringSSL/X509 依赖）

    /// 从任意 X.509 DER 证书中提取原始 SubjectPublicKeyInfo TLV 字节（兼容所有端与算法）。
    public static func extractSPKI(fromCertificateDER der: Data) throws -> Data {
        let bytes = [UInt8](der)
        let cert = try derReadTLV(bytes, at: 0, expectedTag: 0x30)
        let tbs = try derReadTLV(bytes, at: cert.valueStart, expectedTag: 0x30)
        var cursor = tbs.valueStart
        let tbsEnd = tbs.nextOffset

        // 可选 [0] EXPLICIT version
        if cursor < tbsEnd && bytes[cursor] == 0xA0 {
            cursor = try derReadTLV(bytes, at: cursor, expectedTag: 0xA0).nextOffset
        }
        // serialNumber (INTEGER), signature (SEQUENCE), issuer (SEQUENCE), validity (SEQUENCE), subject (SEQUENCE)
        let expectedTags: [UInt8] = [0x02, 0x30, 0x30, 0x30, 0x30]
        for tag in expectedTags {
            cursor = try derReadTLV(bytes, at: cursor, expectedTag: tag).nextOffset
        }
        let spki = try derReadTLV(bytes, at: cursor, expectedTag: 0x30)
        guard spki.nextOffset <= tbsEnd else {
            throw ProtocolV3Error.invalidRecord("x509_spki_bounds")
        }
        return Data(bytes[cursor..<spki.nextOffset])
    }

    private struct DERTLV {
        let valueStart: Int
        let nextOffset: Int
    }

    private static func derReadTLV(_ bytes: [UInt8], at offset: Int, expectedTag: UInt8) throws -> DERTLV {
        guard offset + 2 <= bytes.count, bytes[offset] == expectedTag else {
            throw ProtocolV3Error.invalidRecord("der_tag_mismatch")
        }
        let lenByte = bytes[offset + 1]
        let length: Int
        let valueStart: Int
        if lenByte & 0x80 == 0 {
            length = Int(lenByte)
            valueStart = offset + 2
        } else {
            let count = Int(lenByte & 0x7F)
            guard count >= 1, count <= 4, offset + 2 + count <= bytes.count else {
                throw ProtocolV3Error.invalidRecord("der_length_invalid")
            }
            var acc = 0
            for i in 0..<count {
                acc = (acc << 8) | Int(bytes[offset + 2 + i])
            }
            length = acc
            valueStart = offset + 2 + count
        }
        let nextOffset = valueStart + length
        guard nextOffset <= bytes.count else {
            throw ProtocolV3Error.invalidRecord("der_truncated")
        }
        return DERTLV(valueStart: valueStart, nextOffset: nextOffset)
    }

    private static func derWrap(tag: UInt8, content: [UInt8]) -> [UInt8] {
        var out: [UInt8] = [tag]
        let len = content.count
        if len < 128 {
            out.append(UInt8(len))
        } else if len <= 0xFF {
            out.append(0x81)
            out.append(UInt8(len))
        } else if len <= 0xFFFF {
            out.append(0x82)
            out.append(UInt8((len >> 8) & 0xFF))
            out.append(UInt8(len & 0xFF))
        } else {
            out.append(0x83)
            out.append(UInt8((len >> 16) & 0xFF))
            out.append(UInt8((len >> 8) & 0xFF))
            out.append(UInt8(len & 0xFF))
        }
        out.append(contentsOf: content)
        return out
    }

    private static func derTime(_ date: Date) -> [UInt8] {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let comps = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let y = comps.year ?? 2026
        let mo = comps.month ?? 1
        let d = comps.day ?? 1
        let h = comps.hour ?? 0
        let mi = comps.minute ?? 0
        let s = comps.second ?? 0
        if y >= 1950 && y <= 2049 {
            let str = String(format: "%02d%02d%02d%02d%02d%02dZ", y % 100, mo, d, h, mi, s)
            return derWrap(tag: 0x17, content: Array(str.utf8))
        } else {
            let str = String(format: "%04d%02d%02d%02d%02d%02dZ", y, mo, d, h, mi, s)
            return derWrap(tag: 0x18, content: Array(str.utf8))
        }
    }

    private static func buildSelfSignedP256CertificateDER(
        privateKey: P256.Signing.PrivateKey,
        commonName: String,
        organization: String,
        notBefore: Date,
        notAfter: Date
    ) throws -> Data {
        // OID ecdsa-with-SHA256 (1.2.840.10045.4.3.2), RFC 5758 禁止附加 NULL 参数
        let sigAlgOID: [UInt8] = [0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02]
        let sigAlg = derWrap(tag: 0x30, content: sigAlgOID)

        // version: [0] EXPLICIT INTEGER 2 (v3)
        let version = derWrap(tag: 0xA0, content: [0x02, 0x01, 0x02])

        // serialNumber: 16 字节正整数
        var serialBytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, serialBytes.count, &serialBytes)
        serialBytes[0] = (serialBytes[0] & 0x7F) | 0x01
        let serial = derWrap(tag: 0x02, content: serialBytes)

        // DistinguishedName: CN + O
        let cnAttr = derWrap(tag: 0x30, content: [0x06, 0x03, 0x55, 0x04, 0x03] + derWrap(tag: 0x0C, content: Array(commonName.utf8)))
        let orgAttr = derWrap(tag: 0x30, content: [0x06, 0x03, 0x55, 0x04, 0x0A] + derWrap(tag: 0x0C, content: Array(organization.utf8)))
        let name = derWrap(tag: 0x30, content: derWrap(tag: 0x31, content: cnAttr) + derWrap(tag: 0x31, content: orgAttr))

        // Validity
        let validity = derWrap(tag: 0x30, content: derTime(notBefore) + derTime(notAfter))

        // SubjectPublicKeyInfo（CryptoKit 原生输出完整 RFC 5280 SPKI DER）
        let spki = [UInt8](privateKey.publicKey.derRepresentation)

        // Extensions: BasicConstraints(critical, CA=false) + KeyUsage(critical, digitalSignature|keyAgreement) + ExtKeyUsage(serverAuth, clientAuth)
        let extBasicConstraints = derWrap(tag: 0x30, content:
            [0x06, 0x03, 0x55, 0x1D, 0x13]
            + [0x01, 0x01, 0xFF]
            + derWrap(tag: 0x04, content: [0x30, 0x00])
        )
        let extKeyUsage = derWrap(tag: 0x30, content:
            [0x06, 0x03, 0x55, 0x1D, 0x0F]
            + [0x01, 0x01, 0xFF]
            + derWrap(tag: 0x04, content: [0x03, 0x02, 0x03, 0x88])
        )
        let ekuSeq = derWrap(tag: 0x30, content:
            [0x06, 0x08, 0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01] // serverAuth
            + [0x06, 0x08, 0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x02] // clientAuth
        )
        let extExtKeyUsage = derWrap(tag: 0x30, content:
            [0x06, 0x03, 0x55, 0x1D, 0x25]
            + derWrap(tag: 0x04, content: ekuSeq)
        )
        let extensions = derWrap(tag: 0xA3, content: derWrap(tag: 0x30, content: extBasicConstraints + extKeyUsage + extExtKeyUsage))

        let tbs = derWrap(tag: 0x30, content: version + serial + sigAlg + name + validity + name + spki + extensions)
        let signatureDER = try privateKey.signature(for: Data(tbs)).derRepresentation
        let sigBitString = derWrap(tag: 0x03, content: [0x00] + [UInt8](signatureDER))
        return Data(derWrap(tag: 0x30, content: tbs + sigAlg + sigBitString))
    }

    // MARK: - 通用编码与哈希辅助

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

    public static func strictBase64UrlDecode(_ value: String) -> Data? {
        guard !value.isEmpty, !value.contains("="), !value.contains("+"), !value.contains("/"),
              value.utf8.allSatisfy({ byte in
                  (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122)
                      || (byte >= 48 && byte <= 57) || byte == 45 || byte == 95
              }), value.count % 4 != 1,
              let decoded = base64UrlDecode(value), base64UrlEncode(decoded) == value else { return nil }
        return decoded
    }

    public static func randomData(count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        if count > 0 {
            arc4random_buf(&bytes, count)
        }
        return Data(bytes)
    }

    public static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    public static func dataFromHex(_ value: String) -> Data? {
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
