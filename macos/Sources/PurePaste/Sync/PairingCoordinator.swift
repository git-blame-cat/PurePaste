import CryptoKit
import Foundation

public struct PairingQRCode: Codable, Sendable {
    public let protocolVersion: Int
    public let requestId: String
    public let targetDeviceId: String
    public let targetTLSSPKISHA256: String
    public let host: String
    public let port: Int
    public let hubURL: String?
    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"; case requestId = "request_id"
        case targetDeviceId = "target_device_id"; case targetTLSSPKISHA256 = "target_tls_spki_sha256"
        case host, port; case hubURL = "hub_url"
    }
}

public struct PairRequestBody: Codable, Sendable, Equatable {
    public let protocolVersion: Int
    public let requestId: String
    public let deviceId: String
    public let deviceName: String
    public let platform: String
    public let appVersion: String
    public let ephemeralPublicKey: String
    public let nonceCommitment: String
    public let tlsSPKISHA256: String
    public let replaceExistingSpace: Bool
    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"; case requestId = "request_id"; case deviceId = "device_id"
        case deviceName = "device_name"; case platform; case appVersion = "app_version"
        case ephemeralPublicKey = "ephemeral_public_key"; case nonceCommitment = "nonce_commitment"
        case tlsSPKISHA256 = "tls_spki_sha256"; case replaceExistingSpace = "replace_existing_space"
    }
}

public struct PairRequestResponse: Codable, Sendable {
    public let protocolVersion: Int
    public let requestId: String
    public let deviceId: String
    public let deviceName: String
    public let platform: String
    public let ephemeralPublicKey: String
    public let approverNonceCommitment: String
    public let tlsSPKISHA256: String
    public let expiresAt: String
    public let pollAfterMs: Int
    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"; case requestId = "request_id"; case deviceId = "device_id"
        case deviceName = "device_name"; case platform; case ephemeralPublicKey = "ephemeral_public_key"
        case approverNonceCommitment = "approver_nonce_commitment"; case tlsSPKISHA256 = "tls_spki_sha256"
        case expiresAt = "expires_at"; case pollAfterMs = "poll_after_ms"
    }
}

public struct PairRevealBody: Codable, Sendable {
    public let protocolVersion: Int
    public let requestId: String
    public let applicantNonce: String
    enum CodingKeys: String, CodingKey { case protocolVersion = "protocol_version"; case requestId = "request_id"; case applicantNonce = "applicant_nonce" }
}

public struct PairRevealResponse: Codable, Sendable {
    public let protocolVersion: Int
    public let requestId: String
    public let approverNonce: String
    public let approverProof: String
    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"; case requestId = "request_id"
        case approverNonce = "approver_nonce"; case approverProof = "approver_proof"
    }
}

public struct PairApproveBody: Codable, Sendable {
    public let protocolVersion: Int
    public let requestId: String
    public let sasConfirmed: Bool
    public let applicantProof: String
    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"; case requestId = "request_id"
        case sasConfirmed = "sas_confirmed"; case applicantProof = "applicant_proof"
    }
}

public struct PairApproveResponse: Codable, Sendable {
    public let protocolVersion: Int
    public let requestId: String
    public let state: String
    public let transcriptHash: String?
    public let encryptedBootstrap: String?
    public let commitExpiresAt: String?
    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"; case requestId = "request_id"; case state
        case transcriptHash = "transcript_hash"; case encryptedBootstrap = "encrypted_bootstrap"
        case commitExpiresAt = "commit_expires_at"
    }
}

public struct PairConfirmBody: Codable, Sendable {
    public let protocolVersion: Int
    public let requestId: String
    public let accepted: Bool
    public let confirmProof: String
    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"; case requestId = "request_id"
        case accepted; case confirmProof = "confirm_proof"
    }
}

public struct PairingBootstrap: Codable, Sendable {
    public struct Approver: Codable, Sendable {
        public let deviceId: String; public let deviceName: String; public let platform: String; public let tlsSPKISHA256: String
        enum CodingKeys: String, CodingKey {
            case deviceId = "device_id"; case deviceName = "device_name"; case platform
            case tlsSPKISHA256 = "tls_spki_sha256"
        }
    }
    public let spaceId: String
    public let spaceName: String
    public let keyEpoch: Int
    public let groupKey: String
    public let hubURL: String?
    public let hubToken: String?
    public let approver: Approver
    enum CodingKeys: String, CodingKey {
        case spaceId = "space_id"; case spaceName = "space_name"; case keyEpoch = "key_epoch"
        case groupKey = "group_key"; case hubURL = "hub_url"; case hubToken = "hub_token"; case approver
    }
}

public struct IncomingPairingSummary: Sendable {
    public let requestId: String
    public let deviceId: String
    public let deviceName: String
    public let platform: String
    public let sasCode: String?
}

public actor PairingCoordinator {
    private struct PersistedReveal: Codable {
        let role: String
        let requestId: String
        let deviceId: String
        let publicKey: Data
        let nonce: Data
        let tlsSPKISHA256: Data

        init(_ value: PairingReveal) {
            role = value.role.rawValue; requestId = value.requestId; deviceId = value.deviceId
            publicKey = value.publicKey; nonce = value.nonce; tlsSPKISHA256 = value.tlsSpkiSHA256
        }
    }

    private struct PersistedApproverState: Codable {
        let version: Int
        let request: PairRequestBody
        let privateKey: Data
        let approverNonce: Data
        let applicantCommitment: Data
        let expiresAt: String
        let applicant: PersistedReveal?
        let pairKey: Data?
        let transcriptHash: String?
        let sasCode: String?
        let localApproved: Bool
        let applicantApproved: Bool
        let failures: Int
        let requestResponse: PairRequestResponse
        let approvedResponse: PairApproveResponse?
    }

    private struct ApplicantSession {
        var ephemeral: PairingEphemeral
        let targetDeviceId: String
        let targetName: String
        var targetPin: String
        let expiresAt: Date
        var approver: PairingReveal?
        var approverCommitment: Data?
        var session: PairingSessionKeys?
    }
    private struct ApproverSession {
        let request: PairRequestBody
        var ephemeral: PairingEphemeral
        let applicantCommitment: Data
        let expiresAt: Date
        var applicant: PairingReveal?
        var session: PairingSessionKeys?
        var localApproved = false
        var applicantApproved = false
        var failures = 0
        var requestResponse: PairRequestResponse?
        var approvedResponse: PairApproveResponse?
    }

    private let db: Database
    private let deviceId: String
    private let deviceName: String
    private let identityPin: String
    private var applicants: [String: ApplicantSession] = [:]
    private var approvers: [String: ApproverSession] = [:]
    private var expiryTasks: [String: Task<Void, Never>] = [:]

    public init(database: Database, deviceId: String, deviceName: String, identityPin: String) {
        db = database; self.deviceId = deviceId; self.deviceName = deviceName; self.identityPin = identityPin
        Task { [weak self] in await self?.recoverPersistedApproverSessions() }
    }

    public func qrPayload(port: UInt16, hubURL: String?) throws -> String {
        let payload = PairingQRCode(
            protocolVersion: 2, requestId: UUID().uuidString.lowercased(), targetDeviceId: deviceId,
            targetTLSSPKISHA256: identityPin, host: "\(Host.current().localizedName ?? "purepaste").local",
            port: Int(port), hubURL: hubURL?.isEmpty == false ? hubURL : nil
        )
        return SyncCrypto.base64UrlEncode(try JSONEncoder.protocolV2.encode(payload))
    }

    /// 进程重启后供 UI 恢复仍在 60 秒窗口内的审批入口；不会延长原会话期限。
    public func recoverableIncomingRequests() throws -> [IncomingPairingSummary] {
        for requestId in try SyncCrypto.approverPairingStateRequestIds(deviceId: deviceId) {
            _ = try activeApprover(requestId: requestId)
        }
        return approvers.values
            .filter { $0.expiresAt >= Date() }
            .map {
                .init(
                    requestId: $0.request.requestId, deviceId: $0.request.deviceId,
                    deviceName: $0.request.deviceName, platform: $0.request.platform,
                    sasCode: $0.session?.sasCode
                )
            }
            .sorted { $0.requestId < $1.requestId }
    }

    public func parseQRPayload(_ raw: String) throws -> PairingQRCode {
        guard let data = SyncCrypto.base64UrlDecode(raw.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw ProtocolV2Error.invalidRecord("pairing_qr")
        }
        let payload = try JSONDecoder.protocolV2.decode(PairingQRCode.self, from: data)
        guard payload.protocolVersion == 2, UUID(uuidString: payload.requestId) != nil,
              UUID(uuidString: payload.targetDeviceId) != nil,
              SyncCrypto.base64UrlDecode(payload.targetTLSSPKISHA256)?.count == 32,
              (1...65535).contains(payload.port) else { throw ProtocolV2Error.invalidRecord("pairing_qr") }
        return payload
    }

    public func beginApplicant(
        requestId: String = UUID().uuidString.lowercased(), targetDeviceId: String,
        targetName: String, targetPin: String, replaceExistingSpace: Bool
    ) throws -> PairRequestBody {
        if !targetPin.isEmpty {
            guard let pin = SyncCrypto.base64UrlDecode(targetPin), pin.count == 32 else { throw ProtocolV2Error.invalidRecord("tls_spki_sha256") }
        }
        let ephemeral = try SyncCrypto.makePairingEphemeral(
            role: .applicant, requestId: requestId, deviceId: deviceId,
            tlsSpkiSHA256: try ownPinData()
        )
        applicants[requestId] = .init(
            ephemeral: ephemeral, targetDeviceId: targetDeviceId, targetName: targetName,
            targetPin: targetPin, expiresAt: Date().addingTimeInterval(60)
        )
        return .init(
            protocolVersion: 2, requestId: requestId, deviceId: deviceId, deviceName: deviceName,
            platform: "macos", appVersion: "1.0.0",
            ephemeralPublicKey: SyncCrypto.base64UrlEncode(ephemeral.reveal.publicKey),
            nonceCommitment: SyncCrypto.base64UrlEncode(ephemeral.commitment),
            tlsSPKISHA256: identityPin, replaceExistingSpace: replaceExistingSpace
        )
    }

    public func acceptRequest(_ request: PairRequestBody, sourceKey: String) throws -> (PairRequestResponse, IncomingPairingSummary) {
        guard request.protocolVersion == 2, UUID(uuidString: request.requestId) != nil,
              request.platform == "macos" || request.platform == "windows" || request.platform == "android",
              let publicKey = SyncCrypto.base64UrlDecode(request.ephemeralPublicKey), publicKey.count == 65,
              let commitment = SyncCrypto.base64UrlDecode(request.nonceCommitment), commitment.count == 32,
              let pin = SyncCrypto.base64UrlDecode(request.tlsSPKISHA256), pin.count == 32 else {
            throw ProtocolV2Error.invalidRecord("pair_request")
        }
        if let existing = try activeApprover(requestId: request.requestId) {
            guard existing.request == request, let response = existing.requestResponse else {
                throw ProtocolV2Error.invalidRecord("request_id_conflict")
            }
            try db.persistPairingRequestResponse(
                requestId: request.requestId, response: JSONEncoder.protocolV2.encode(response)
            )
            return (response, .init(
                requestId: request.requestId, deviceId: request.deviceId, deviceName: request.deviceName,
                platform: request.platform, sasCode: existing.session?.sasCode
            ))
        }
        let requestData = try JSONEncoder.protocolV2.encode(request)
        if let saved = try db.admitPairingRequest(
            requestId: request.requestId, requestSHA256: SyncCrypto.sha256Hex(requestData), sourceKey: sourceKey,
            peerDeviceId: request.deviceId, peerDeviceName: request.deviceName, peerPlatform: request.platform,
            peerPin: request.tlsSPKISHA256
        ) {
            let response = try JSONDecoder.protocolV2.decode(PairRequestResponse.self, from: saved)
            if let restored = try activeApprover(requestId: request.requestId) {
                guard restored.request == request, let restoredResponse = restored.requestResponse else {
                    try? discardApprover(requestId: request.requestId)
                    throw ProtocolV2Error.invalidRecord("request_id_conflict")
                }
                let restoredData = try JSONEncoder.protocolV2.encode(restoredResponse)
                let savedData = try JSONEncoder.protocolV2.encode(response)
                guard restoredData == savedData else {
                    try? discardApprover(requestId: request.requestId)
                    throw ProtocolV2Error.invalidRecord("request_id_conflict")
                }
            }
            return (response, .init(
                requestId: request.requestId, deviceId: request.deviceId, deviceName: request.deviceName,
                platform: request.platform, sasCode: approvers[request.requestId]?.session?.sasCode
            ))
        }
        let ephemeral = try SyncCrypto.makePairingEphemeral(
            role: .approver, requestId: request.requestId, deviceId: deviceId, tlsSpkiSHA256: try ownPinData()
        )
        let expires = Date().addingTimeInterval(60)
        let response = PairRequestResponse(
            protocolVersion: 2, requestId: request.requestId, deviceId: deviceId, deviceName: deviceName,
            platform: "macos", ephemeralPublicKey: SyncCrypto.base64UrlEncode(ephemeral.reveal.publicKey),
            approverNonceCommitment: SyncCrypto.base64UrlEncode(ephemeral.commitment), tlsSPKISHA256: identityPin,
            expiresAt: Database.timestamp(expires), pollAfterMs: 1_000
        )
        let state = ApproverSession(
            request: request, ephemeral: ephemeral, applicantCommitment: commitment,
            expiresAt: expires, requestResponse: response
        )
        try persistApprover(state)
        approvers[request.requestId] = state
        scheduleExpiry(requestId: request.requestId, expiresAt: expires)
        try db.persistPairingRequestResponse(
            requestId: request.requestId, response: JSONEncoder.protocolV2.encode(response)
        )
        return (response, .init(requestId: request.requestId, deviceId: request.deviceId, deviceName: request.deviceName, platform: request.platform, sasCode: nil))
    }

    public func receiveRequestResponse(_ response: PairRequestResponse, observedTLSPin: String) throws -> PairRevealBody {
        guard var state = applicants[response.requestId], state.expiresAt >= Date(), response.protocolVersion == 2,
              response.deviceId == state.targetDeviceId,
              (state.targetPin.isEmpty || response.tlsSPKISHA256 == state.targetPin),
              response.tlsSPKISHA256 == observedTLSPin,
              let publicKey = SyncCrypto.base64UrlDecode(response.ephemeralPublicKey), publicKey.count == 65,
              let commitment = SyncCrypto.base64UrlDecode(response.approverNonceCommitment), commitment.count == 32,
              let pin = SyncCrypto.base64UrlDecode(response.tlsSPKISHA256) else { throw ProtocolV2Error.invalidRecord("pair_response") }
        state.targetPin = response.tlsSPKISHA256
        state.approver = PairingReveal(
            role: .approver, requestId: response.requestId, deviceId: response.deviceId,
            publicKey: publicKey, nonce: Data(), tlsSpkiSHA256: pin
        )
        state.approverCommitment = commitment; applicants[response.requestId] = state
        return .init(protocolVersion: 2, requestId: response.requestId, applicantNonce: SyncCrypto.base64UrlEncode(state.ephemeral.reveal.nonce))
    }

    public func reveal(_ body: PairRevealBody) throws -> (PairRevealResponse, IncomingPairingSummary) {
        guard var state = try activeApprover(requestId: body.requestId), body.protocolVersion == 2,
              let nonce = SyncCrypto.base64UrlDecode(body.applicantNonce), nonce.count == 32,
              let publicKey = SyncCrypto.base64UrlDecode(state.request.ephemeralPublicKey),
              let pin = SyncCrypto.base64UrlDecode(state.request.tlsSPKISHA256) else { throw ProtocolV2Error.invalidRecord("pair_reveal") }
        let applicant = PairingReveal(
            role: .applicant, requestId: body.requestId, deviceId: state.request.deviceId,
            publicKey: publicKey, nonce: nonce, tlsSpkiSHA256: pin
        )
        guard SyncCrypto.verifyPairingCommitment(state.applicantCommitment, reveal: applicant) else {
            state.failures += 1
            if state.failures >= 3 {
                try? persistApprover(state) // 删除失败时保留不可恢复的 failures=3 墓碑。
                try? discardApprover(requestId: body.requestId)
            }
            else {
                do { try persistApprover(state); approvers[body.requestId] = state }
                catch { try? discardApprover(requestId: body.requestId) }
            }
            db.recordPairingVerificationFailure(requestId: body.requestId)
            throw ProtocolV2Error.authenticationFailed
        }
        let session = try SyncCrypto.derivePairingSession(
            localPrivateKey: state.ephemeral.privateKey, applicant: applicant, approver: state.ephemeral.reveal
        )
        state.applicant = applicant; state.session = session
        try persistApprover(state); approvers[body.requestId] = state
        return (
            .init(
                protocolVersion: 2, requestId: body.requestId,
                approverNonce: SyncCrypto.base64UrlEncode(state.ephemeral.reveal.nonce),
                approverProof: SyncCrypto.base64UrlEncode(SyncCrypto.pairingPossessionProof(role: .approver, session: session))
            ),
            .init(
                requestId: body.requestId, deviceId: state.request.deviceId, deviceName: state.request.deviceName,
                platform: state.request.platform, sasCode: session.sasCode
            )
        )
    }

    public func receiveReveal(_ response: PairRevealResponse) throws -> String {
        guard var state = applicants[response.requestId], state.expiresAt >= Date(),
              var approver = state.approver, let commitment = state.approverCommitment,
              let nonce = SyncCrypto.base64UrlDecode(response.approverNonce), nonce.count == 32,
              let proof = SyncCrypto.base64UrlDecode(response.approverProof) else { throw ProtocolV2Error.invalidRecord("pair_reveal_response") }
        approver = PairingReveal(
            role: approver.role, requestId: approver.requestId, deviceId: approver.deviceId,
            publicKey: approver.publicKey, nonce: nonce, tlsSpkiSHA256: approver.tlsSpkiSHA256
        )
        guard SyncCrypto.verifyPairingCommitment(commitment, reveal: approver) else { throw ProtocolV2Error.authenticationFailed }
        let session = try SyncCrypto.derivePairingSession(
            localPrivateKey: state.ephemeral.privateKey, applicant: state.ephemeral.reveal, approver: approver
        )
        guard SyncCrypto.secureCompare(proof, SyncCrypto.pairingPossessionProof(role: .approver, session: session)) else {
            throw ProtocolV2Error.authenticationFailed
        }
        state.approver = approver; state.session = session; applicants[response.requestId] = state
        return session.sasCode
    }

    public func applicantApproval(requestId: String, confirmed: Bool) throws -> PairApproveBody {
        guard let state = applicants[requestId], let session = state.session else { throw ProtocolV2Error.invalidRecord("pair_state") }
        return .init(
            protocolVersion: 2, requestId: requestId, sasConfirmed: confirmed,
            applicantProof: SyncCrypto.base64UrlEncode(SyncCrypto.pairingPossessionProof(role: .applicant, session: session))
        )
    }

    public func setLocalApproval(requestId: String, approved: Bool) {
        let restored: ApproverSession?
        do { restored = try activeApprover(requestId: requestId) } catch { return }
        guard var state = restored else { return }
        state.localApproved = approved
        if !approved {
            state.failures = 3
            try? persistApprover(state)
            try? discardApprover(requestId: requestId)
        }
        else if (try? persistApprover(state)) != nil { approvers[requestId] = state }
    }

    public func approve(_ body: PairApproveBody, bootstrap: PairingBootstrap) throws -> PairApproveResponse {
        if body.protocolVersion == 2, let persisted = db.loadPendingPairingApproval(requestId: body.requestId) {
            return .init(
                protocolVersion: 2, requestId: body.requestId, state: "approved",
                transcriptHash: persisted.transcript,
                encryptedBootstrap: SyncCrypto.base64UrlEncode(persisted.encrypted),
                commitExpiresAt: persisted.expiresAt
            )
        }
        guard var state = try activeApprover(requestId: body.requestId), let session = state.session,
              body.protocolVersion == 2 else {
            throw ProtocolV2Error.authenticationFailed
        }
        guard body.sasConfirmed, let proof = SyncCrypto.base64UrlDecode(body.applicantProof),
              SyncCrypto.secureCompare(proof, SyncCrypto.pairingPossessionProof(role: .applicant, session: session)) else {
            state.failures += 1
            if state.failures >= 3 {
                try? persistApprover(state)
                try? discardApprover(requestId: body.requestId)
            }
            else {
                do { try persistApprover(state); approvers[body.requestId] = state }
                catch { try? discardApprover(requestId: body.requestId) }
            }
            db.recordPairingVerificationFailure(requestId: body.requestId)
            throw ProtocolV2Error.authenticationFailed
        }
        if let approved = state.approvedResponse { return approved }
        state.applicantApproved = true
        try persistApprover(state); approvers[body.requestId] = state
        guard state.localApproved else {
            return .init(protocolVersion: 2, requestId: body.requestId, state: "pending", transcriptHash: nil, encryptedBootstrap: nil, commitExpiresAt: nil)
        }
        let plaintext = try JSONEncoder.protocolV2.encode(bootstrap)
        let aad = Data("pair:2:\(body.requestId):\(session.transcriptHashHex):bootstrap".utf8)
        let encrypted = try SyncCrypto.sealEnvelope(plaintext: plaintext, encKey: session.pairKey, aad: aad)
        let commitExpiry = Date().addingTimeInterval(600)
        try db.persistPairingCommit(
            requestId: body.requestId, peerDeviceId: state.request.deviceId,
            peerPin: state.request.tlsSPKISHA256, transcriptHash: session.transcriptHashHex,
            encryptedBootstrap: encrypted,
            confirmTrueHash: SyncCrypto.sha256Hex(SyncCrypto.pairingConfirmationProof(requestId: body.requestId, accepted: true, session: session)),
            confirmFalseHash: SyncCrypto.sha256Hex(SyncCrypto.pairingConfirmationProof(requestId: body.requestId, accepted: false, session: session)),
            expiresAt: commitExpiry
        )
        let response = PairApproveResponse(
            protocolVersion: 2, requestId: body.requestId, state: "approved",
            transcriptHash: session.transcriptHashHex, encryptedBootstrap: SyncCrypto.base64UrlEncode(encrypted),
            commitExpiresAt: Database.timestamp(commitExpiry)
        )
        state.approvedResponse = response
        try persistApprover(state); approvers[body.requestId] = state
        return response
    }

    public func openBootstrap(_ response: PairApproveResponse) throws -> (PairingBootstrap, PairConfirmBody) {
        guard let state = applicants[response.requestId], let session = state.session,
              response.state == "approved", response.transcriptHash == session.transcriptHashHex,
              let encoded = response.encryptedBootstrap, let encrypted = SyncCrypto.base64UrlDecode(encoded) else {
            throw ProtocolV2Error.invalidRecord("encrypted_bootstrap")
        }
        let aad = Data("pair:2:\(response.requestId):\(session.transcriptHashHex):bootstrap".utf8)
        let plaintext = try SyncCrypto.openEnvelope(envelope: encrypted, encKey: session.pairKey, aadBuilder: { _ in aad }).0
        let bootstrap = try JSONDecoder.protocolV2.decode(PairingBootstrap.self, from: plaintext)
        let proof = SyncCrypto.pairingConfirmationProof(requestId: response.requestId, accepted: true, session: session)
        let confirmation = PairConfirmBody(
            protocolVersion: 2, requestId: response.requestId, accepted: true,
            confirmProof: SyncCrypto.base64UrlEncode(proof)
        )
        return (bootstrap, confirmation)
    }

    /// 仅生成当前 applicant 会话的确认凭据。true 确认必须在空间/首 peer 事务提交后由引擎持久化。
    public func applicantConfirmation(requestId: String, accepted: Bool) throws -> PairConfirmBody {
        guard let state = applicants[requestId], let session = state.session else {
            throw ProtocolV2Error.invalidRecord("pair_session_not_found")
        }
        let proof = SyncCrypto.pairingConfirmationProof(
            requestId: requestId, accepted: accepted, session: session
        )
        return .init(
            protocolVersion: 2, requestId: requestId, accepted: accepted,
            confirmProof: SyncCrypto.base64UrlEncode(proof)
        )
    }

    public func confirm(_ body: PairConfirmBody, peer: StoredSyncPeer) throws -> Bool {
        guard body.protocolVersion == 2, let proof = SyncCrypto.base64UrlDecode(body.confirmProof) else {
            throw ProtocolV2Error.invalidRecord("pair_confirm")
        }
        _ = try? activeApprover(requestId: body.requestId) // 同步清理已经超过 60 秒的会话秘密。
        let persistedPeer = db.pairingPeer(requestId: body.requestId, authenticatedEpoch: peer.authenticatedEpoch) ?? peer
        let confirmed = try db.confirmPairingCommit(
            requestId: body.requestId, accepted: body.accepted, proof: proof, peer: persistedPeer
        )
        if confirmed { try discardApprover(requestId: body.requestId) }
        return confirmed
    }

    private func activeApprover(requestId: String) throws -> ApproverSession? {
        if let state = approvers[requestId] {
            guard state.expiresAt >= Date(), state.failures < 3 else {
                try discardApprover(requestId: requestId)
                return nil
            }
            return state
        }
        do {
            guard let restored = try restoreApprover(requestId: requestId) else { return nil }
            approvers[requestId] = restored
            scheduleExpiry(requestId: requestId, expiresAt: restored.expiresAt)
            return restored
        } catch {
            try? discardApprover(requestId: requestId)
            throw error
        }
    }

    private func persistApprover(_ state: ApproverSession) throws {
        guard let response = state.requestResponse, state.failures >= 0, state.failures <= 3 else {
            throw ProtocolV2Error.invalidRecord("pair_state")
        }
        let sessionMaterial: (Data?, String?, String?)
        if let session = state.session {
            sessionMaterial = (
                session.pairKey.withUnsafeBytes { Data($0) },
                session.transcriptHashHex,
                session.sasCode
            )
        } else {
            sessionMaterial = (nil, nil, nil)
        }
        let persisted = PersistedApproverState(
            version: 2,
            request: state.request,
            privateKey: state.ephemeral.privateKey.rawRepresentation,
            approverNonce: state.ephemeral.reveal.nonce,
            applicantCommitment: state.applicantCommitment,
            expiresAt: Database.timestamp(state.expiresAt),
            applicant: state.applicant.map(PersistedReveal.init),
            pairKey: sessionMaterial.0,
            transcriptHash: sessionMaterial.1,
            sasCode: sessionMaterial.2,
            localApproved: state.localApproved,
            applicantApproved: state.applicantApproved,
            failures: state.failures,
            requestResponse: response,
            approvedResponse: state.approvedResponse
        )
        try SyncCrypto.saveApproverPairingState(
            JSONEncoder.protocolV2.encode(persisted), deviceId: deviceId, requestId: state.request.requestId
        )
    }

    private func restoreApprover(requestId: String) throws -> ApproverSession? {
        guard let encoded = try SyncCrypto.loadApproverPairingState(
            deviceId: deviceId, requestId: requestId
        ) else { return nil }
        let persisted = try JSONDecoder.protocolV2.decode(PersistedApproverState.self, from: encoded)
        guard persisted.version == 2, persisted.request.protocolVersion == 2,
              persisted.request.requestId == requestId,
              persisted.requestResponse.protocolVersion == 2,
              persisted.requestResponse.requestId == requestId,
              persisted.requestResponse.deviceId == deviceId,
              persisted.requestResponse.platform == "macos",
              persisted.requestResponse.tlsSPKISHA256 == identityPin,
              persisted.failures >= 0, persisted.failures < 3,
              let expiresAt = Database.parseTimestamp(persisted.expiresAt),
              persisted.requestResponse.expiresAt == persisted.expiresAt,
              let applicantCommitment = SyncCrypto.base64UrlDecode(persisted.request.nonceCommitment),
              applicantCommitment.count == 32,
              SyncCrypto.secureCompare(applicantCommitment, persisted.applicantCommitment),
              let applicantPublic = SyncCrypto.base64UrlDecode(persisted.request.ephemeralPublicKey),
              applicantPublic.count == 65,
              let applicantPin = SyncCrypto.base64UrlDecode(persisted.request.tlsSPKISHA256),
              applicantPin.count == 32 else {
            throw ProtocolV2Error.invalidRecord("persisted_pair_state")
        }
        guard expiresAt >= Date() else {
            try discardApprover(requestId: requestId)
            return nil
        }
        let privateKey = try P256.KeyAgreement.PrivateKey(rawRepresentation: persisted.privateKey)
        let approverReveal = PairingReveal(
            role: .approver, requestId: requestId, deviceId: deviceId,
            publicKey: privateKey.publicKey.x963Representation,
            nonce: persisted.approverNonce, tlsSpkiSHA256: try ownPinData()
        )
        let ephemeral = PairingEphemeral(
            privateKey: privateKey, reveal: approverReveal,
            commitment: SyncCrypto.pairingCommitment(binding: approverReveal.binding)
        )
        guard persisted.approverNonce.count == 32,
              persisted.requestResponse.ephemeralPublicKey == SyncCrypto.base64UrlEncode(approverReveal.publicKey),
              persisted.requestResponse.approverNonceCommitment == SyncCrypto.base64UrlEncode(ephemeral.commitment) else {
            throw ProtocolV2Error.invalidRecord("persisted_pair_ephemeral")
        }

        var applicant: PairingReveal?
        var session: PairingSessionKeys?
        if let savedApplicant = persisted.applicant {
            guard savedApplicant.role == PairingRole.applicant.rawValue,
                  savedApplicant.requestId == requestId,
                  savedApplicant.deviceId == persisted.request.deviceId,
                  savedApplicant.publicKey == applicantPublic,
                  savedApplicant.tlsSPKISHA256 == applicantPin,
                  savedApplicant.nonce.count == 32 else {
                throw ProtocolV2Error.invalidRecord("persisted_pair_applicant")
            }
            let reveal = PairingReveal(
                role: .applicant, requestId: requestId, deviceId: savedApplicant.deviceId,
                publicKey: savedApplicant.publicKey, nonce: savedApplicant.nonce,
                tlsSpkiSHA256: savedApplicant.tlsSPKISHA256
            )
            guard SyncCrypto.verifyPairingCommitment(applicantCommitment, reveal: reveal),
                  let pairKey = persisted.pairKey, pairKey.count == 32,
                  let transcript = persisted.transcriptHash, let sas = persisted.sasCode else {
                throw ProtocolV2Error.invalidRecord("persisted_pair_session")
            }
            let derived = try SyncCrypto.derivePairingSession(
                localPrivateKey: privateKey, applicant: reveal, approver: approverReveal
            )
            let derivedKey = derived.pairKey.withUnsafeBytes { Data($0) }
            guard SyncCrypto.secureCompare(derivedKey, pairKey),
                  derived.transcriptHashHex == transcript, derived.sasCode == sas else {
                throw ProtocolV2Error.authenticationFailed
            }
            applicant = reveal; session = derived
        } else if persisted.pairKey != nil || persisted.transcriptHash != nil || persisted.sasCode != nil {
            throw ProtocolV2Error.invalidRecord("persisted_pair_session")
        }
        if let approved = persisted.approvedResponse {
            guard approved.protocolVersion == 2, approved.requestId == requestId,
                  approved.state == "approved", approved.transcriptHash == session?.transcriptHashHex else {
                throw ProtocolV2Error.invalidRecord("persisted_pair_approval")
            }
        }
        return .init(
            request: persisted.request, ephemeral: ephemeral,
            applicantCommitment: applicantCommitment, expiresAt: expiresAt,
            applicant: applicant, session: session,
            localApproved: persisted.localApproved,
            applicantApproved: persisted.applicantApproved,
            failures: persisted.failures,
            requestResponse: persisted.requestResponse,
            approvedResponse: persisted.approvedResponse
        )
    }

    private func recoverPersistedApproverSessions() {
        guard let requestIds = try? SyncCrypto.approverPairingStateRequestIds(deviceId: deviceId) else { return }
        for requestId in requestIds {
            do { _ = try activeApprover(requestId: requestId) }
            catch { try? discardApprover(requestId: requestId) }
        }
    }

    private func scheduleExpiry(requestId: String, expiresAt: Date) {
        expiryTasks.removeValue(forKey: requestId)?.cancel()
        let delay = max(0, expiresAt.timeIntervalSinceNow)
        expiryTasks[requestId] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.expireApprover(requestId: requestId, expectedExpiry: expiresAt)
        }
    }

    private func expireApprover(requestId: String, expectedExpiry: Date) {
        guard expectedExpiry <= Date() else { return }
        try? discardApprover(requestId: requestId)
    }

    private func discardApprover(requestId: String) throws {
        approvers.removeValue(forKey: requestId)
        expiryTasks.removeValue(forKey: requestId)?.cancel()
        try SyncCrypto.deleteApproverPairingState(deviceId: deviceId, requestId: requestId)
    }

    private func ownPinData() throws -> Data {
        guard let data = SyncCrypto.base64UrlDecode(identityPin), data.count == 32 else {
            throw ProtocolV2Error.invalidRecord("local_tls_spki")
        }
        return data
    }
}
