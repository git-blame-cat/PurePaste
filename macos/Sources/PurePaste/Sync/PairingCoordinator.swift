import CryptoKit
import Foundation

struct IncomingPairSessionView: Sendable {
    let requestId: String
    let deviceId: String
    let deviceName: String
    let platform: String
    let sasCode: String
    let tlsSPKIPin: String
}

/// Protocol Suite v3 P-256 ECDH + SAS 承诺/揭示配对协调器（支持 hub_tls_spki_sha256 透传与 10 分钟/24 小时持久化确认）。
actor PairingCoordinator {
    private struct ApproverSession {
        let requestId: String
        let applicantDeviceId: String
        let applicantDeviceName: String
        let applicantPlatform: String
        let applicantPubKey: Data
        let applicantCommitment: Data
        let applicantSPKI: Data
        let approverEphemeral: PairingEphemeral
        var sessionKeys: PairingSessionKeys?
        var approvedByUser: Bool = false
        var rejectedByUser: Bool = false
        var verificationFailures: Int = 0
        let expiresAt: Date
    }

    private let db: Database
    private let deviceId: String
    private var deviceName: String
    private let identityPin: String
    private var approverSessions: [String: ApproverSession] = [:]

    init(database: Database, deviceId: String, deviceName: String, identityPin: String) {
        self.db = database
        self.deviceId = deviceId.lowercased()
        self.deviceName = deviceName
        self.identityPin = identityPin
    }

    func updateDeviceName(_ name: String) {
        deviceName = name
    }

    func parseQRPayload(_ raw: String) throws -> PairingQRCode {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let dataStr: String
        if let comps = URLComponents(string: trimmed),
           let q = comps.queryItems?.first(where: { $0.name == "data" })?.value {
            dataStr = q
        } else {
            dataStr = trimmed
        }
        guard let decoded = SyncCrypto.strictBase64UrlDecode(dataStr) ?? Data(trimmed.utf8) as Data?,
              let qr = try? JSONDecoder.protocolV3.decode(PairingQRCode.self, from: decoded) else {
            throw ProtocolV3Error.invalidRecord("pairing_qr")
        }
        guard qr.protocolVersion == ProtocolV3.protocolVersion else {
            throw ProtocolV3Error.unsupportedProtocol
        }
        guard SyncCrypto.strictBase64UrlDecode(qr.targetTLSSPKISHA256)?.count == 32 else {
            throw ProtocolV3Error.invalidRecord("tls_spki_sha256")
        }
        return qr
    }

    // MARK: - 批准端（Approver）处理 /lan/v3/pair/*

    func handleRequest(_ body: PairRequestBody, observedClientSPKI: String?) throws -> PairRequestResponse {
        guard body.protocolVersion == ProtocolV3.protocolVersion else { throw ProtocolV3Error.unsupportedProtocol }
        guard let appPub = SyncCrypto.strictBase64UrlDecode(body.ephemeralPublicKey), appPub.count == 65,
              let appCommit = SyncCrypto.strictBase64UrlDecode(body.nonceCommitment), appCommit.count == 32,
              let appSPKI = SyncCrypto.strictBase64UrlDecode(body.tlsSPKISHA256), appSPKI.count == 32,
              let selfSPKI = SyncCrypto.strictBase64UrlDecode(identityPin) else {
            throw ProtocolV3Error.invalidRecord("pair_request_crypto")
        }
        // 强制校验 mTLS 客户端证书 SPKI 指纹与申请体声明一致，防止中间人替换指纹
        guard let observedClientSPKI,
              let observedBytes = SyncCrypto.strictBase64UrlDecode(observedClientSPKI),
              SyncCrypto.secureCompare(appSPKI, observedBytes) else {
            throw ProtocolV3Error.protocolFailure(code: "tls_pin_mismatch", message: "对端 TLS 客户端证书指纹校验失败")
        }

        pruneExpired()
        let ephemeral = try SyncCrypto.makePairingEphemeral(
            role: .approver, requestId: body.requestId, deviceId: deviceId, tlsSpkiSHA256: selfSPKI
        )
        let expires = Date().addingTimeInterval(60)
        approverSessions[body.requestId] = ApproverSession(
            requestId: body.requestId,
            applicantDeviceId: body.deviceId.lowercased(),
            applicantDeviceName: body.deviceName,
            applicantPlatform: body.platform,
            applicantPubKey: appPub,
            applicantCommitment: appCommit,
            applicantSPKI: appSPKI,
            approverEphemeral: ephemeral,
            expiresAt: expires
        )
        return PairRequestResponse(
            protocolVersion: ProtocolV3.protocolVersion,
            requestId: body.requestId,
            deviceId: deviceId,
            deviceName: deviceName,
            platform: "macos",
            ephemeralPublicKey: SyncCrypto.base64UrlEncode(ephemeral.reveal.publicKey),
            approverNonceCommitment: SyncCrypto.base64UrlEncode(ephemeral.commitment),
            tlsSPKISHA256: identityPin,
            expiresAt: Database.timestamp(expires),
            pollAfterMs: 1000
        )
    }

    func handleReveal(_ body: PairRevealBody) throws -> (PairRevealResponse, IncomingPairSessionView) {
        guard body.protocolVersion == ProtocolV3.protocolVersion else { throw ProtocolV3Error.unsupportedProtocol }
        guard var session = approverSessions[body.requestId], session.expiresAt > Date() else {
            throw ProtocolV3Error.protocolFailure(code: "pair_request_not_found", message: "配对会话不存在或已过期")
        }
        guard let appNonce = SyncCrypto.strictBase64UrlDecode(body.applicantNonce), appNonce.count == 32 else {
            session.verificationFailures += 1
            if session.verificationFailures >= 3 { approverSessions.removeValue(forKey: body.requestId) } else { approverSessions[body.requestId] = session }
            throw ProtocolV3Error.invalidRecord("applicant_nonce")
        }
        let appReveal = PairingReveal(
            role: .applicant, requestId: body.requestId, deviceId: session.applicantDeviceId,
            publicKey: session.applicantPubKey, nonce: appNonce, tlsSpkiSHA256: session.applicantSPKI
        )
        guard SyncCrypto.verifyPairingCommitment(session.applicantCommitment, reveal: appReveal) else {
            session.verificationFailures += 1
            if session.verificationFailures >= 3 { approverSessions.removeValue(forKey: body.requestId) } else { approverSessions[body.requestId] = session }
            throw ProtocolV3Error.protocolFailure(code: "invalid_commitment", message: "申请方承诺校验失败")
        }

        let keys = try SyncCrypto.derivePairingSession(
            localPrivateKey: session.approverEphemeral.privateKey,
            applicant: appReveal,
            approver: session.approverEphemeral.reveal
        )
        session.sessionKeys = keys
        approverSessions[body.requestId] = session

        let proof = SyncCrypto.pairingPossessionProof(role: .approver, session: keys)
        let resp = PairRevealResponse(
            protocolVersion: ProtocolV3.protocolVersion,
            requestId: body.requestId,
            approverNonce: SyncCrypto.base64UrlEncode(session.approverEphemeral.reveal.nonce),
            approverProof: SyncCrypto.base64UrlEncode(proof)
        )
        let view = IncomingPairSessionView(
            requestId: body.requestId, deviceId: session.applicantDeviceId,
            deviceName: session.applicantDeviceName, platform: session.applicantPlatform,
            sasCode: keys.sasCode, tlsSPKIPin: SyncCrypto.base64UrlEncode(session.applicantSPKI)
        )
        return (resp, view)
    }

    func setUserDecision(requestId: String, approved: Bool) {
        guard var s = approverSessions[requestId] else { return }
        s.approvedByUser = approved
        s.rejectedByUser = !approved
        approverSessions[requestId] = s
    }

    func handleApprove(
        _ body: PairApproveBody,
        spaceId: String,
        spaceName: String,
        keyEpoch: Int,
        groupKey: Data,
        hubURL: String?,
        hubToken: String?,
        hubTLSSPKISHA256: String?
    ) throws -> PairApproveResponse {
        guard body.protocolVersion == ProtocolV3.protocolVersion else { throw ProtocolV3Error.unsupportedProtocol }

        // 若已持久化最小提交记录，先校验未中止、未过期、sasConfirmed 及申请方持有证明，再幂等返回
        if let existing = db.loadPairingCommit(requestId: body.requestId) {
            if existing.state == "aborted" || !body.sasConfirmed {
                throw ProtocolV3Error.protocolFailure(code: "pair_rejected", message: "配对请求已中止")
            }
            if let exp = Database.parseTimestamp(existing.commitExpiresAt), exp <= Date() {
                throw ProtocolV3Error.protocolFailure(code: "pair_request_not_found", message: "配对提交记录已过期")
            }
            guard let appProof = SyncCrypto.strictBase64UrlDecode(body.applicantProof), !appProof.isEmpty else {
                throw ProtocolV3Error.protocolFailure(code: "invalid_proof", message: "申请方密钥持有证明无效")
            }
            if !existing.applicantProofSHA256.isEmpty {
                let proofHash = SyncCrypto.sha256Hex(appProof)
                guard SyncCrypto.secureCompare(Data(proofHash.utf8), Data(existing.applicantProofSHA256.utf8)) else {
                    throw ProtocolV3Error.protocolFailure(code: "invalid_proof", message: "申请方密钥持有证明不匹配")
                }
            }
            return PairApproveResponse(
                protocolVersion: ProtocolV3.protocolVersion,
                requestId: body.requestId,
                state: "approved",
                transcriptHash: existing.transcriptHash,
                encryptedBootstrap: SyncCrypto.base64UrlEncode(existing.encryptedBootstrap),
                commitExpiresAt: existing.commitExpiresAt
            )
        }

        guard var session = approverSessions[body.requestId], session.expiresAt > Date(), let keys = session.sessionKeys else {
            throw ProtocolV3Error.protocolFailure(code: "pair_request_not_found", message: "配对会话不存在或已过期")
        }
        if session.rejectedByUser {
            approverSessions.removeValue(forKey: body.requestId)
            throw ProtocolV3Error.protocolFailure(code: "pair_rejected", message: "对方已拒绝此次配对请求")
        }
        guard let appProof = SyncCrypto.strictBase64UrlDecode(body.applicantProof),
              SyncCrypto.secureCompare(appProof, SyncCrypto.pairingPossessionProof(role: .applicant, session: keys)) else {
            session.verificationFailures += 1
            if session.verificationFailures >= 3 { approverSessions.removeValue(forKey: body.requestId) } else { approverSessions[body.requestId] = session }
            throw ProtocolV3Error.protocolFailure(code: "invalid_proof", message: "申请方密钥持有证明无效")
        }
        if !body.sasConfirmed {
            approverSessions.removeValue(forKey: body.requestId)
            throw ProtocolV3Error.protocolFailure(code: "pair_rejected", message: "申请方已取消此次配对")
        }
        guard session.approvedByUser else {
            return PairApproveResponse(
                protocolVersion: ProtocolV3.protocolVersion,
                requestId: body.requestId,
                state: "pending",
                transcriptHash: nil, encryptedBootstrap: nil, commitExpiresAt: nil
            )
        }

        let now = Database.timestamp(Date())
        let applicantId = session.applicantDeviceId.lowercased()
        let applicantSPKI = SyncCrypto.base64UrlEncode(session.applicantSPKI)
        var signedMembers: [SignedMemberRecord] = []
        var selfTicket: SignedMemberRecord?
        if let localIdentity = db.localIdentity {
            for p in db.listSyncPeers(includeRevoked: false) where p.deviceId != applicantId && p.deviceId != deviceId.lowercased() {
                if let rec = try? db.buildSignedMemberRecord(
                    identity: localIdentity, spaceId: spaceId, keyEpoch: keyEpoch,
                    targetDeviceId: p.deviceId, targetDeviceName: p.deviceName,
                    targetPlatform: p.platform, targetSPKI: p.tlsSPKISHA256, now: now
                ) {
                    signedMembers.append(rec)
                }
            }
            selfTicket = try? db.buildSignedMemberRecord(
                identity: localIdentity, spaceId: spaceId, keyEpoch: keyEpoch,
                targetDeviceId: applicantId, targetDeviceName: session.applicantDeviceName,
                targetPlatform: session.applicantPlatform, targetSPKI: applicantSPKI, now: now
            )
        }
        let bootstrap = PairBootstrapPayload(
            spaceId: spaceId.lowercased(),
            spaceName: spaceName,
            keyEpoch: keyEpoch,
            groupKey: SyncCrypto.base64UrlEncode(groupKey),
            hubURL: hubURL?.isEmpty == false ? hubURL : nil,
            hubToken: hubToken?.isEmpty == false ? hubToken : nil,
            hubTLSSPKISHA256: hubTLSSPKISHA256?.isEmpty == false ? hubTLSSPKISHA256 : nil,
            approverDeviceId: deviceId,
            approverDeviceName: deviceName,
            approverPlatform: "macos",
            approverTLSSPKISHA256: identityPin,
            members: signedMembers,
            selfTicket: selfTicket,
            removedDevices: db.listRemovedPeers().filter { r in
                !(r.deviceId.lowercased() == applicantId && (r.restoredAtMs == nil || r.removedAtMs > r.restoredAtMs!))
            }
        )
        let plain = try JSONEncoder.protocolV3.encode(bootstrap)
        let aad = SyncCrypto.pairingBootstrapAAD(requestId: body.requestId, transcriptHashHex: keys.transcriptHashHex)
        let sealed = try SyncCrypto.sealEnvelope(plaintext: plain, encKey: keys.pairKey, aad: aad, flags: 0)

        let trueProof = SyncCrypto.pairingConfirmationProof(requestId: body.requestId, accepted: true, session: keys)
        let falseProof = SyncCrypto.pairingConfirmationProof(requestId: body.requestId, accepted: false, session: keys)
        let commitExpires = Database.timestamp(Date().addingTimeInterval(600))

        try db.savePairingCommit(StoredPairingCommit(
            requestId: body.requestId,
            peerDeviceId: session.applicantDeviceId,
            peerDeviceName: session.applicantDeviceName,
            peerPlatform: session.applicantPlatform,
            peerTLSSPKISHA256: SyncCrypto.base64UrlEncode(session.applicantSPKI),
            transcriptHash: keys.transcriptHashHex,
            encryptedBootstrap: sealed,
            confirmTrueSHA256: SyncCrypto.sha256Hex(trueProof),
            confirmFalseSHA256: SyncCrypto.sha256Hex(falseProof),
            applicantProofSHA256: SyncCrypto.sha256Hex(appProof),
            state: "pending",
            commitExpiresAt: commitExpires
        ))
        // 持久化完成后立刻销毁临时私钥与 pair_key
        approverSessions.removeValue(forKey: body.requestId)

        return PairApproveResponse(
            protocolVersion: ProtocolV3.protocolVersion,
            requestId: body.requestId,
            state: "approved",
            transcriptHash: keys.transcriptHashHex,
            encryptedBootstrap: SyncCrypto.base64UrlEncode(sealed),
            commitExpiresAt: commitExpires
        )
    }

    func handleConfirm(_ body: PairConfirmBody, currentEpoch: Int) throws {
        guard body.protocolVersion == ProtocolV3.protocolVersion else { throw ProtocolV3Error.unsupportedProtocol }
        guard let commit = db.loadPairingCommit(requestId: body.requestId) else {
            throw ProtocolV3Error.protocolFailure(code: "pair_request_not_found", message: "未找到配对提交记录")
        }
        guard let proofBytes = SyncCrypto.strictBase64UrlDecode(body.confirmProof) else {
            throw ProtocolV3Error.protocolFailure(code: "invalid_proof", message: "确认证明无效")
        }
        let proofSHA = SyncCrypto.sha256Hex(proofBytes)
        let expected = body.accepted ? commit.confirmTrueSHA256 : commit.confirmFalseSHA256
        guard SyncCrypto.secureCompare(Data(proofSHA.utf8), Data(expected.utf8)) else {
            throw ProtocolV3Error.protocolFailure(code: "invalid_proof", message: "确认证明不匹配")
        }
        if commit.state == "committed" {
            if body.accepted { return }
            throw ProtocolV3Error.protocolFailure(code: "confirm_conflict", message: "配对状态冲突")
        }
        if commit.state == "aborted" {
            if !body.accepted { return }
            throw ProtocolV3Error.protocolFailure(code: "confirm_conflict", message: "配对状态冲突")
        }
        if let exp = Database.parseTimestamp(commit.commitExpiresAt), exp < Date() {
            throw ProtocolV3Error.protocolFailure(code: "confirm_expired", message: "配对确认窗口已过期")
        }
        try db.finalizePairingCommit(requestId: body.requestId, accepted: body.accepted, currentEpoch: currentEpoch)
    }

    private func pruneExpired() {
        let now = Date()
        approverSessions = approverSessions.filter { $0.value.expiresAt > now }
    }
}
