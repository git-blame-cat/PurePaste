import CryptoKit
import Foundation
import Network
import NIOHTTP1

// MARK: - 配对协议、设备撤销恢复、Hub-First 密钥轮换与离开空间

extension SyncEngine {
    func handleLANPairRequest(path: String, body: Data, observedClientSPKI: String?) async -> LANHTTPResponse {
        do {
            switch path {
            case "/lan/v3/pair/request":
                let req = try JSONDecoder.protocolV3.decode(PairRequestBody.self, from: body)
                let resp = try await pairing.handleRequest(req, observedClientSPKI: observedClientSPKI)
                return .json(status: .accepted, body: try JSONEncoder.protocolV3.encode(resp))
            case "/lan/v3/pair/reveal":
                let req = try JSONDecoder.protocolV3.decode(PairRevealBody.self, from: body)
                let (resp, view) = try await pairing.handleReveal(req)
                incomingPairRequest = IncomingPairRequest(
                    requestId: view.requestId, deviceId: view.deviceId,
                    deviceName: view.deviceName, platform: view.platform,
                    comparisonCode: view.sasCode, tlsSPKIPin: view.tlsSPKIPin
                )
                return .json(body: try JSONEncoder.protocolV3.encode(resp))
            case "/lan/v3/pair/approve":
                let req = try JSONDecoder.protocolV3.decode(PairApproveBody.self, from: body)
                guard let groupKey = SyncCrypto.loadGroupKey(spaceId: activeSpaceId, keyEpoch: activeKeyEpoch) else {
                    return .json(status: .internalServerError, body: ProtocolV3.protocolError(code: "missing_group_key", message: "本机缺少空间密钥"))
                }
                let s = settingsProvider()
                let state = try db.activeSyncState()
                let resp: PairApproveResponse
                do {
                    resp = try await pairing.handleApprove(
                        req, spaceId: activeSpaceId, spaceName: state.spaceName,
                        keyEpoch: activeKeyEpoch, groupKey: groupKey,
                        hubURL: s.cloudEnabled ? s.hubUrl : nil,
                        hubToken: s.cloudEnabled ? currentHubToken() : nil,
                        hubTLSSPKISHA256: s.cloudEnabled ? s.resolvedHubTlsSpkiPin : nil
                    )
                } catch let err as ProtocolV3Error {
                    if case .protocolFailure(let code, _) = err, code == "pair_rejected",
                       incomingPairRequest?.requestId == req.requestId {
                        incomingPairRequest = nil
                    }
                    throw err
                }
                let status: HTTPResponseStatus = resp.state == "pending" ? .accepted : .ok
                return .json(status: status, body: try JSONEncoder.protocolV3.encode(resp))
            case "/lan/v3/pair/confirm":
                let req = try JSONDecoder.protocolV3.decode(PairConfirmBody.self, from: body)
                try await pairing.handleConfirm(req, currentEpoch: activeKeyEpoch)
                incomingPairRequest = nil
                refreshCachedPairedPeers()
                onSyncStatusChanged?()
                if req.accepted {
                    scheduleSyncPump()
                }
                let statusStr = req.accepted ? "committed" : "aborted"
                return .json(body: try JSONSerialization.data(withJSONObject: ["protocol_version": 3, "status": statusStr]))
            default:
                return .json(status: .notFound, body: ProtocolV3.protocolError(code: "endpoint_not_found", message: "未知配对端点"))
            }
        } catch let err as ProtocolV3Error {
            if case .protocolFailure(let code, let msg) = err {
                let status: HTTPResponseStatus = code == "pair_rejected" ? .forbidden : .badRequest
                return .json(status: status, body: ProtocolV3.protocolError(code: code, message: msg))
            }
            return .json(status: .badRequest, body: ProtocolV3.protocolError(code: "invalid_request", message: err.localizedDescription))
        } catch {
            return .json(status: .badRequest, body: ProtocolV3.protocolError(code: "invalid_request", message: error.localizedDescription))
        }
    }

    public func approveIncomingPairRequest() {
        guard let req = incomingPairRequest else { return }
        Task { await pairing.setUserDecision(requestId: req.requestId, approved: true) }
    }

    public func rejectIncomingPairRequest() {
        guard let req = incomingPairRequest else { return }
        incomingPairRequest = nil
        Task { await pairing.setUserDecision(requestId: req.requestId, approved: false) }
    }

    public func importPairingPayload(_ raw: String) async throws {
        let qr = try await pairing.parseQRPayload(raw)
        guard let port = NWEndpoint.Port(rawValue: UInt16(qr.port)) else { throw ProtocolV3Error.invalidRecord("port") }
        let dev = NearbyLanDevice(
            deviceId: qr.targetDeviceId.lowercased(), deviceName: qr.targetDeviceName ?? qr.host,
            platform: "unknown", spaceId: qr.spaceId ?? "", port: qr.port,
            isSameSpace: false, endpoint: .hostPort(host: .name(qr.host, nil), port: port),
            tlsSPKIPin: qr.targetTLSSPKISHA256
        )
        pendingJoinDevice = dev
        joinAttempt = NearbyJoinAttempt(
            requestId: qr.requestId, targetDeviceId: dev.deviceId, targetDeviceName: dev.deviceName,
            comparisonCode: "------", state: .spaceConflict,
            lastError: "确认加入「\(dev.deviceName)」的同步空间？本机全部剪贴板历史将完整保留"
        )
    }

    public func requestJoinNearbyDevice(_ device: NearbyLanDevice, replaceExistingSpace: Bool) {
        if !replaceExistingSpace {
            pendingJoinDevice = device
            joinAttempt = NearbyJoinAttempt(
                requestId: UUID().uuidString.lowercased(), targetDeviceId: device.deviceId,
                targetDeviceName: device.deviceName, comparisonCode: "------",
                state: .spaceConflict, lastError: "切换空间只清理旧同步路线，本机历史完整保留"
            )
            return
        }
        Task { await beginApplicantPairing(device: device, requestId: UUID().uuidString.lowercased()) }
    }

    public func confirmPendingSpaceSwitch() {
        guard let dev = pendingJoinDevice else { return }
        let reqId = joinAttempt?.requestId ?? UUID().uuidString.lowercased()
        pendingJoinDevice = nil
        Task { await beginApplicantPairing(device: dev, requestId: reqId) }
    }

    public func cancelPendingSpaceSwitch() {
        pendingJoinDevice = nil
        joinAttempt = nil
    }

    private func beginApplicantPairing(device: NearbyLanDevice, requestId: String) async {
        joinAttempt = NearbyJoinAttempt(
            requestId: requestId, targetDeviceId: device.deviceId, targetDeviceName: device.deviceName,
            comparisonCode: "------", state: .pending, lastError: nil
        )
        do {
            guard let selfSPKI = SyncCrypto.strictBase64UrlDecode(identityPin) else { throw ProtocolV3Error.invalidRecord("self_spki") }
            let eph = try SyncCrypto.makePairingEphemeral(role: .applicant, requestId: requestId, deviceId: deviceId, tlsSpkiSHA256: selfSPKI)
            let reqBody = PairRequestBody(
                requestId: requestId, deviceId: deviceId, deviceName: deviceName, platform: "macos", appVersion: UpdateClient.currentAppVersion,
                ephemeralPublicKey: SyncCrypto.base64UrlEncode(eph.reveal.publicKey),
                nonceCommitment: SyncCrypto.base64UrlEncode(eph.commitment),
                tlsSPKISHA256: identityPin, replaceExistingSpace: true
            )
            let r1 = try await lanClient.send(
                endpoint: device.endpoint, pinnedSPKI: device.tlsSPKIPin,
                method: .POST, pathAndQuery: "/lan/v3/pair/request",
                headers: [("Content-Type", "application/json")],
                body: try JSONEncoder.protocolV3.encode(reqBody), timeoutSeconds: 15
            )
            guard r1.status == .accepted || r1.status == .ok,
                  let observedPin = r1.tlsPeerPin,
                  let resp1 = try? JSONDecoder.protocolV3.decode(PairRequestResponse.self, from: r1.body),
                  resp1.tlsSPKISHA256 == observedPin,
                  let apvPub = SyncCrypto.strictBase64UrlDecode(resp1.ephemeralPublicKey),
                  let apvCommit = SyncCrypto.strictBase64UrlDecode(resp1.approverNonceCommitment),
                  let apvSPKI = SyncCrypto.strictBase64UrlDecode(resp1.tlsSPKISHA256) else {
                throw ProtocolV3Error.protocolFailure(code: "pair_request_failed", message: "配对申请被拒绝或证书指纹不匹配")
            }

            let revealBody = PairRevealBody(requestId: requestId, applicantNonce: SyncCrypto.base64UrlEncode(eph.reveal.nonce))
            let r2 = try await lanClient.send(
                endpoint: device.endpoint, pinnedSPKI: observedPin,
                method: .POST, pathAndQuery: "/lan/v3/pair/reveal",
                headers: [("Content-Type", "application/json")],
                body: try JSONEncoder.protocolV3.encode(revealBody), timeoutSeconds: 15
            )
            guard r2.status == .ok,
                  let resp2 = try? JSONDecoder.protocolV3.decode(PairRevealResponse.self, from: r2.body),
                  let apvNonce = SyncCrypto.strictBase64UrlDecode(resp2.approverNonce),
                  let apvProof = SyncCrypto.strictBase64UrlDecode(resp2.approverProof) else {
                throw ProtocolV3Error.protocolFailure(code: "pair_reveal_failed", message: "对端揭示阶段校验失败")
            }

            let apvReveal = PairingReveal(
                role: .approver, requestId: requestId, deviceId: resp1.deviceId.lowercased(),
                publicKey: apvPub, nonce: apvNonce, tlsSpkiSHA256: apvSPKI
            )
            guard SyncCrypto.verifyPairingCommitment(apvCommit, reveal: apvReveal) else {
                throw ProtocolV3Error.protocolFailure(code: "invalid_commitment", message: "对端承诺验证失败")
            }
            let sessionKeys = try SyncCrypto.derivePairingSession(localPrivateKey: eph.privateKey, applicant: eph.reveal, approver: apvReveal)
            guard SyncCrypto.secureCompare(apvProof, SyncCrypto.pairingPossessionProof(role: .approver, session: sessionKeys)) else {
                throw ProtocolV3Error.protocolFailure(code: "invalid_proof", message: "对端密钥持有证明失败")
            }

            pendingJoinDevice = device
            activeJoinEphemeral = eph
            activeJoinSessionKeys = sessionKeys
            activeJoinTargetPin = observedPin
            activeJoinRequestId = requestId
            joinAttempt = NearbyJoinAttempt(
                requestId: requestId, targetDeviceId: device.deviceId, targetDeviceName: resp1.deviceName,
                comparisonCode: sessionKeys.sasCode, state: .sasVerify, lastError: nil
            )
        } catch {
            joinAttempt = NearbyJoinAttempt(
                requestId: requestId, targetDeviceId: device.deviceId, targetDeviceName: device.deviceName,
                comparisonCode: "------", state: .failed, lastError: error.localizedDescription
            )
        }
    }

    public func confirmJoinAttempt(_ confirmed: Bool) {
        guard let device = pendingJoinDevice, let sessionKeys = activeJoinSessionKeys,
              let targetPin = activeJoinTargetPin, let requestId = activeJoinRequestId else {
            joinAttempt = nil; pendingJoinDevice = nil; activeJoinEphemeral = nil; activeJoinSessionKeys = nil
            activeJoinTargetPin = nil; activeJoinRequestId = nil
            return
        }
        guard confirmed else {
            // 申请方拒绝 SAS 时主动发 sas_confirmed=false，让批准端立即收起弹窗
            let appProof = SyncCrypto.pairingPossessionProof(role: .applicant, session: sessionKeys)
            let rejectBody = PairApproveBody(
                requestId: requestId, sasConfirmed: false,
                applicantProof: SyncCrypto.base64UrlEncode(appProof)
            )
            let client = lanClient
            Task {
                if let encoded = try? JSONEncoder.protocolV3.encode(rejectBody) {
                    _ = try? await client.send(
                        endpoint: device.endpoint, pinnedSPKI: targetPin,
                        method: .POST, pathAndQuery: "/lan/v3/pair/approve",
                        headers: [("Content-Type", "application/json")],
                        body: encoded, timeoutSeconds: 5
                    )
                }
            }
            joinAttempt = nil; pendingJoinDevice = nil; activeJoinEphemeral = nil; activeJoinSessionKeys = nil
            activeJoinTargetPin = nil; activeJoinRequestId = nil
            return
        }
        joinAttempt?.state = .pending
        Task { await pollApproveAndCommit(device: device, requestId: requestId, sessionKeys: sessionKeys, targetPin: targetPin) }
    }

    private func pollApproveAndCommit(device: NearbyLanDevice, requestId: String, sessionKeys: PairingSessionKeys, targetPin: String) async {
        let appProof = SyncCrypto.pairingPossessionProof(role: .applicant, session: sessionKeys)
        let approveBody = PairApproveBody(requestId: requestId, sasConfirmed: true, applicantProof: SyncCrypto.base64UrlEncode(appProof))
        for _ in 0..<45 {
            do {
                let r = try await lanClient.send(
                    endpoint: device.endpoint, pinnedSPKI: targetPin,
                    method: .POST, pathAndQuery: "/lan/v3/pair/approve",
                    headers: [("Content-Type", "application/json")],
                    body: try JSONEncoder.protocolV3.encode(approveBody), timeoutSeconds: 10
                )
                if r.status == .forbidden {
                    clearJoinScratchState()
                    joinAttempt?.state = .failed; joinAttempt?.lastError = "对方已拒绝配对请求"; return
                }
                if r.status == .badRequest || r.status == .notFound || r.status == .conflict {
                    clearJoinScratchState()
                    joinAttempt?.state = .failed; joinAttempt?.lastError = "配对会话已失效或冲突（HTTP \(r.status.code)）"; return
                }
                if r.status == .accepted {
                    try? await Task.sleep(for: .seconds(1))
                    continue
                }
                guard r.status == .ok,
                      let resp = try? JSONDecoder.protocolV3.decode(PairApproveResponse.self, from: r.body),
                      resp.state == "approved",
                      let encB64 = resp.encryptedBootstrap,
                      let encData = SyncCrypto.strictBase64UrlDecode(encB64) else {
                    try? await Task.sleep(for: .seconds(1))
                    continue
                }
                if let respHash = resp.transcriptHash, respHash.lowercased() != sessionKeys.transcriptHashHex.lowercased() {
                    throw ProtocolV3Error.protocolFailure(code: "transcript_mismatch", message: "配对会话摘要不匹配")
                }
                let aad = SyncCrypto.pairingBootstrapAAD(requestId: requestId, transcriptHashHex: sessionKeys.transcriptHashHex)
                let (plain, _) = try SyncCrypto.openEnvelope(envelope: encData, encKey: sessionKeys.pairKey, aadBuilder: { _ in aad })
                let bootstrap = try JSONDecoder.protocolV3.decode(PairBootstrapPayload.self, from: plain)
                guard let groupKey = SyncCrypto.strictBase64UrlDecode(bootstrap.groupKey), groupKey.count == 32 else {
                    throw ProtocolV3Error.invalidRecord("group_key")
                }

                // 原子切换空间：先写 vault.enc -> 派生新代次密钥 -> 单事务切 SQLite 并重算索引 -> 持久化 confirm 后发送
                try SyncCrypto.saveGroupKey(groupKey, spaceId: bootstrap.spaceId, keyEpoch: bootstrap.keyEpoch)
                if let token = bootstrap.hubToken, !token.isEmpty {
                    try SyncCrypto.saveHubToken(token, spaceId: bootstrap.spaceId, keyEpoch: bootstrap.keyEpoch)
                }
                let newKeys = try SyncCrypto.deriveKeys(groupKey: groupKey, spaceId: bootstrap.spaceId.lowercased(), keyEpoch: bootstrap.keyEpoch)
                let approverHost = PeerDirectory.hostString(from: device.endpoint)
                let newState = try db.commitPairingBootstrap(
                    bootstrap: bootstrap, newKeys: newKeys,
                    approverHost: approverHost, approverPort: device.port
                )
                db.clearPendingRotationPlan()
                hubEpochStale = false
                activeSpaceId = newState.spaceId
                activeSpaceName = newState.spaceName
                activeKeyEpoch = newState.keyEpoch
                keys = newKeys
                refreshCachedPairedPeers()
                updateCachedHubAppliedSeq(db.hubCursor().applied)

                let confirmProof = SyncCrypto.pairingConfirmationProof(requestId: requestId, accepted: true, session: sessionKeys)
                let confirmBody = PairConfirmBody(requestId: requestId, accepted: true, confirmProof: SyncCrypto.base64UrlEncode(confirmProof))
                let confirmData = try JSONEncoder.protocolV3.encode(confirmBody)
                let pendingConfirm = PersistedPendingPairConfirm(
                    requestId: requestId,
                    spaceId: newState.spaceId,
                    approverDeviceId: device.deviceId.lowercased(),
                    approverHost: approverHost,
                    approverPort: device.port,
                    approverPin: targetPin,
                    confirmBodyBase64: confirmData.base64EncodedString(),
                    expiresAtMs: Int64(Date().timeIntervalSince1970 * 1000) + 10 * 60 * 1000
                )
                db.savePendingPairConfirm(pendingConfirm)
                await deliverPendingPairConfirm(pendingConfirm, directEndpoint: device.endpoint)

                clearJoinScratchState()
                joinAttempt = nil
                onPairingConfigApplied?(bootstrap.hubURL, bootstrap.hubTLSSPKISHA256)
                reconnectNow()
                return
            } catch {
                clearJoinScratchState()
                joinAttempt?.state = .failed; joinAttempt?.lastError = error.localizedDescription
                return
            }
        }
        clearJoinScratchState()
        joinAttempt?.state = .failed; joinAttempt?.lastError = "等待对方确认超时"
    }

    private func clearJoinScratchState() {
        pendingJoinDevice = nil
        activeJoinEphemeral = nil
        activeJoinSessionKeys = nil
        activeJoinTargetPin = nil
        activeJoinRequestId = nil
    }

    func resumePendingPairConfirmIfNeeded() async {
        guard let pending = db.loadPendingPairConfirm() else { return }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        if pending.spaceId != activeSpaceId || nowMs > pending.expiresAtMs {
            db.clearPendingPairConfirm()
            return
        }
        await deliverPendingPairConfirm(pending, directEndpoint: nil)
    }

    private func deliverPendingPairConfirm(_ pending: PersistedPendingPairConfirm, directEndpoint: NWEndpoint?) async {
        guard let body = Data(base64Encoded: pending.confirmBodyBase64) else {
            db.clearPendingPairConfirm()
            return
        }
        let endpoint: NWEndpoint? = directEndpoint
            ?? peerDirectory.route(for: pending.approverDeviceId)?.endpoint
            ?? {
                guard let host = pending.approverHost, !host.isEmpty,
                      let port = NWEndpoint.Port(rawValue: UInt16(clamping: pending.approverPort)) else { return nil }
                return .hostPort(host: NWEndpoint.Host(host), port: port)
            }()
        guard let endpoint else { return }
        if let resp = try? await lanClient.send(
            endpoint: endpoint, pinnedSPKI: pending.approverPin,
            method: .POST, pathAndQuery: "/lan/v3/pair/confirm",
            headers: [("Content-Type", "application/json")],
            body: body, timeoutSeconds: 10
        ) {
            // 200 成功或 404/409 终态均清理持久化待发记录，网络抖动保留待下次同步泵补发
            if resp.status == .ok || resp.status == .notFound || resp.status == .conflict || resp.status == .forbidden {
                db.clearPendingPairConfirm()
            }
        }
    }

    // MARK: - 设备管理、Hub-First 密钥轮换（Epoch Cutover）与离开空间

    public func pairedDevices(includeRevoked: Bool) -> [StoredSyncPeer] {
        db.listSyncPeers(includeRevoked: includeRevoked)
    }

    public func revokePeer(_ peerId: String) throws {
        let lower = peerId.lowercased()
        let spki = db.listSyncPeers(includeRevoked: true).first(where: { $0.deviceId == lower })?.tlsSPKISHA256
        try db.setPeerRevoked(deviceId: lower, spki: spki, revoked: true)
        peerDirectory.markPeerOffline(lower)
        publishPeerDirectoryState()
        refreshCachedPairedPeers()
        if let hub {
            Task { try? await hub.deleteDevice(deviceId: lower) }
        }
        onSyncStatusChanged?()
        scheduleSyncPump()
    }

    public func restorePeer(_ peerId: String) throws {
        try db.setPeerRevoked(deviceId: peerId.lowercased(), spki: nil, revoked: false)
        refreshCachedPairedPeers()
        onSyncStatusChanged?()
        scheduleSyncPump()
    }

    /// Hub-First Epoch Cutover：先持久化待下发计划（保留旧 epoch 密钥）→ 优先切换 Hub（失败立即中止零脑裂）→ 提交本机新代次 → 推送在线 LAN 对端并将离线设备保留待上线自动补发。
    public func prepareKeyRotation() async throws -> KeyRotationPlan {
        let fromEpoch = activeKeyEpoch
        let toEpoch = fromEpoch + 1
        let oldKeys = keys
        let newGroupKey = SyncCrypto.generateGroupKey()
        let s = settingsProvider()
        let currentToken = currentHubToken().trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedHubURL = s.hubUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedHubPin = s.resolvedHubTlsSpkiPin.trimmingCharacters(in: .whitespacesAndNewlines)
        let rotationId = SyncCrypto.uuidV7()
        let createdAt = Database.timestamp(Date())
        let plain = KeyRotatePlaintext(
            spaceId: activeSpaceId, toKeyEpoch: toEpoch,
            groupKey: SyncCrypto.base64UrlEncode(newGroupKey),
            hubURL: (s.cloudEnabled && !normalizedHubURL.isEmpty) ? normalizedHubURL : nil,
            hubToken: (s.cloudEnabled && !currentToken.isEmpty) ? currentToken : nil,
            hubTLSSPKISHA256: (s.cloudEnabled && !normalizedHubPin.isEmpty) ? normalizedHubPin : nil,
            rotatedByDeviceId: deviceId
        )
        let aad = SyncCrypto.keyRotateAAD(
            spaceId: activeSpaceId, fromEpoch: fromEpoch, toEpoch: toEpoch,
            rotationId: rotationId, senderDeviceId: deviceId, createdAt: createdAt
        )
        let sealed = try SyncCrypto.sealEnvelope(plaintext: try JSONEncoder.protocolV3.encode(plain), encKey: oldKeys.encKey, aad: aad, flags: 0)
        let reqBody = try JSONEncoder.protocolV3.encode(KeyRotateRequestBody(
            spaceId: activeSpaceId, fromKeyEpoch: fromEpoch, toKeyEpoch: toEpoch,
            senderDeviceId: deviceId, rotationId: rotationId, createdAt: createdAt,
            encryptedPayload: SyncCrypto.base64UrlEncode(sealed)
        ))

        let allActivePeers = db.listSyncPeers(includeRevoked: false)
        var plan = PersistedPendingRotation(
            rotationId: rotationId,
            spaceId: activeSpaceId,
            fromEpoch: fromEpoch,
            toEpoch: toEpoch,
            requestBodyBase64: reqBody.base64EncodedString(),
            pendingPeerIds: allActivePeers.map(\.deviceId)
        )
        db.savePendingRotationPlan(plan)

        // 1. 若配置了云端 Hub，必须先完成 Hub Epoch Cutover；失败即中止，绝不提前提交本机引发脑裂
        var hubCutoverDone = false
        if s.cloudEnabled, !s.hubUrl.isEmpty, let url = URL(string: s.hubUrl), !currentToken.isEmpty {
            do {
                if let activeHub = hub {
                    try await activeHub.epochCutover(fromEpoch: fromEpoch, toEpoch: toEpoch, rotationId: rotationId)
                } else {
                    let tempClient = try HubClient(
                        baseURL: url, deviceId: deviceId, spaceId: activeSpaceId,
                        keyEpoch: fromEpoch, token: currentToken, tlsSpkiPin: s.resolvedHubTlsSpkiPin
                    )
                    defer { Task { await tempClient.disconnect() } }
                    try await tempClient.epochCutover(fromEpoch: fromEpoch, toEpoch: toEpoch, rotationId: rotationId)
                }
                hubCutoverDone = true
            } catch {
                db.clearPendingRotationPlan()
                throw error
            }
        }

        // 2. 本机原子提交新 epoch（保留旧 fromEpoch 密钥供离线对端补发签验）
        try SyncCrypto.saveGroupKey(newGroupKey, spaceId: activeSpaceId, keyEpoch: toEpoch)
        if !currentToken.isEmpty {
            try SyncCrypto.saveHubToken(currentToken, spaceId: activeSpaceId, keyEpoch: toEpoch)
        }
        let newKeys = try SyncCrypto.deriveKeys(groupKey: newGroupKey, spaceId: activeSpaceId, keyEpoch: toEpoch)
        try db.applyEpochCutover(toEpoch: toEpoch, newKeys: newKeys)
        hubEpochStale = false
        activeKeyEpoch = toEpoch
        keys = newKeys

        // 3. 向所有在线 LAN 对端推送；未在线设备留在 plan.pendingPeerIds 等待上线自动下发
        var delivered: [String] = []
        var missed: [String] = []
        for peer in allActivePeers {
            if await sendKeyRotateBody(reqBody, fromEpoch: fromEpoch, oldLanAuthKey: oldKeys.lanAuthKey, to: peer) {
                delivered.append(peer.deviceName)
                plan.pendingPeerIds.removeAll { $0 == peer.deviceId }
            } else {
                missed.append(peer.deviceName)
            }
        }
        if plan.pendingPeerIds.isEmpty {
            db.clearPendingRotationPlan()
        } else {
            db.savePendingRotationPlan(plan)
        }

        reconnectNow()
        return KeyRotationPlan(
            spaceId: activeSpaceId, fromEpoch: fromEpoch, toEpoch: toEpoch,
            deliveredDeviceNames: delivered, missedDeviceNames: missed, hubCutoverDone: hubCutoverDone
        )
    }

    func deliverPendingRotationIfNeeded(peerId: String) async {
        let lowerId = peerId.lowercased()
        guard var plan = db.loadPendingRotationPlan(),
              plan.spaceId == activeSpaceId,
              plan.toEpoch == activeKeyEpoch,
              plan.pendingPeerIds.contains(lowerId),
              let reqBody = Data(base64Encoded: plan.requestBodyBase64),
              let oldGroupKey = SyncCrypto.loadGroupKey(spaceId: activeSpaceId, keyEpoch: plan.fromEpoch),
              let oldKeys = try? SyncCrypto.deriveKeys(groupKey: oldGroupKey, spaceId: activeSpaceId, keyEpoch: plan.fromEpoch),
              let peer = db.listSyncPeers(includeRevoked: false).first(where: { $0.deviceId == lowerId }) else {
            return
        }
        if await sendKeyRotateBody(reqBody, fromEpoch: plan.fromEpoch, oldLanAuthKey: oldKeys.lanAuthKey, to: peer) {
            plan.pendingPeerIds.removeAll { $0 == lowerId }
            if plan.pendingPeerIds.isEmpty {
                db.clearPendingRotationPlan()
            } else {
                db.savePendingRotationPlan(plan)
            }
        }
    }

    private func sendKeyRotateBody(_ reqBody: Data, fromEpoch: Int, oldLanAuthKey: SymmetricKey, to peer: StoredSyncPeer) async -> Bool {
        guard let route = peerDirectory.route(for: peer.deviceId) else { return false }
        let path = "/lan/v3/key-rotate"
        let ts = String(Int(Date().timeIntervalSince1970))
        let sig = SyncCrypto.lanHmacSignature(
            method: "POST", pathAndQuery: path, timestamp: ts,
            deviceId: deviceId, spaceId: activeSpaceId, keyEpoch: fromEpoch, lanAuthKey: oldLanAuthKey
        )
        if let resp = try? await lanClient.send(
            endpoint: route.endpoint, peerId: peer.deviceId, pinnedSPKI: peer.tlsSPKISHA256,
            method: .POST, pathAndQuery: path,
            headers: [
                ("Content-Type", "application/json"),
                ("X-Device-Id", deviceId), ("X-Space-Id", activeSpaceId),
                ("X-Key-Epoch", "\(fromEpoch)"), ("X-Timestamp", ts), ("X-Lan-Signature", sig),
                ("X-Lan-Port", "\(localLanPort)")
            ],
            body: reqBody, timeoutSeconds: 10
        ), resp.status == HTTPResponseStatus.ok {
            return true
        }
        return false
    }

    func handleLANKeyRotate(body: Data, senderId: String) async -> LANHTTPResponse {
        do {
            let req = try JSONDecoder.protocolV3.decode(KeyRotateRequestBody.self, from: body)
            let bodyHash = SyncCrypto.sha256Hex(body)
            // 同一 rotation_id + 相同载荷重放直接返回幂等成功，彻底避免网络重试被 409 拒绝
            if db.isExactKeyRotationReplay(
                rotationId: req.rotationId, spaceId: req.spaceId,
                fromEpoch: req.fromKeyEpoch, toEpoch: req.toKeyEpoch, bodySHA256: bodyHash
            ) {
                let resp = try JSONSerialization.data(withJSONObject: [
                    "protocol_version": 3, "status": "committed", "to_key_epoch": req.toKeyEpoch
                ])
                return .json(body: resp)
            }
            guard req.protocolVersion == ProtocolV3.protocolVersion, req.spaceId == activeSpaceId,
                  req.fromKeyEpoch == activeKeyEpoch, req.toKeyEpoch > req.fromKeyEpoch,
                  req.senderDeviceId.lowercased() == senderId,
                  let sealed = SyncCrypto.strictBase64UrlDecode(req.encryptedPayload) else {
                return .json(status: .conflict, body: ProtocolV3.protocolError(code: "key_epoch_conflict", message: "密钥轮换参数冲突"))
            }
            let aad = SyncCrypto.keyRotateAAD(
                spaceId: req.spaceId, fromEpoch: req.fromKeyEpoch, toEpoch: req.toKeyEpoch,
                rotationId: req.rotationId, senderDeviceId: req.senderDeviceId, createdAt: req.createdAt
            )
            let (plain, _) = try SyncCrypto.openEnvelope(envelope: sealed, encKey: keys.encKey, aadBuilder: { _ in aad })
            let payload = try JSONDecoder.protocolV3.decode(KeyRotatePlaintext.self, from: plain)
            guard payload.spaceId == activeSpaceId, payload.toKeyEpoch == req.toKeyEpoch,
                  let newGroupKey = SyncCrypto.strictBase64UrlDecode(payload.groupKey), newGroupKey.count == 32 else {
                return .json(status: .badRequest, body: ProtocolV3.protocolError(code: "invalid_payload", message: "轮换载荷无效"))
            }
            try SyncCrypto.saveGroupKey(newGroupKey, spaceId: activeSpaceId, keyEpoch: payload.toKeyEpoch)
            let incomingToken = payload.hubToken?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let token = incomingToken, !token.isEmpty {
                try SyncCrypto.saveHubToken(token, spaceId: activeSpaceId, keyEpoch: payload.toKeyEpoch)
            } else if let prevToken = SyncCrypto.loadHubToken(spaceId: activeSpaceId, keyEpoch: req.fromKeyEpoch), !prevToken.isEmpty {
                // 对端未携带新 token 时沿用旧代次 Hub Token，避免切代后云端鉴权断链
                try SyncCrypto.saveHubToken(prevToken, spaceId: activeSpaceId, keyEpoch: payload.toKeyEpoch)
            }
            let newKeys = try SyncCrypto.deriveKeys(groupKey: newGroupKey, spaceId: activeSpaceId, keyEpoch: payload.toKeyEpoch)
            try db.applyEpochCutover(toEpoch: payload.toKeyEpoch, newKeys: newKeys)
            db.saveKeyRotationMarker(
                rotationId: req.rotationId, spaceId: req.spaceId,
                fromEpoch: req.fromKeyEpoch, toEpoch: req.toKeyEpoch, bodySHA256: bodyHash
            )
            hubEpochStale = false
            activeKeyEpoch = payload.toKeyEpoch
            keys = newKeys
            let resp = try JSONSerialization.data(withJSONObject: [
                "protocol_version": 3, "status": "committed", "to_key_epoch": payload.toKeyEpoch
            ])
            return .json(body: resp, afterSend: { [weak self] in
                Task { @MainActor in
                    self?.onRotationHubConfigReceived?(payload.hubURL, payload.hubTLSSPKISHA256)
                    self?.reconnectNow()
                }
            })
        } catch {
            return .json(status: .badRequest, body: ProtocolV3.protocolError(code: "key_rotate_failed", message: error.localizedDescription))
        }
    }

    public func leaveCurrentSpace() async throws {
        stop()
        db.clearPendingRotationPlan()
        db.clearPendingPairConfirm()
        SyncCrypto.deleteAllSpaceSecrets(spaceId: activeSpaceId)

        let newSpaceId = SyncCrypto.uuidV7()
        let freshKey = SyncCrypto.generateGroupKey()
        try SyncCrypto.saveGroupKey(freshKey, spaceId: newSpaceId, keyEpoch: 1)
        let freshKeys = try SyncCrypto.deriveKeys(groupKey: freshKey, spaceId: newSpaceId, keyEpoch: 1)
        let fresh = try db.resetToFreshLocalSpace(spaceId: newSpaceId, spaceName: "\(deviceName) 的同步空间", newKeys: freshKeys)
        keys = freshKeys
        activeSpaceId = fresh.spaceId
        activeSpaceName = fresh.spaceName
        activeKeyEpoch = fresh.keyEpoch
        hubEpochStale = false
        hubLatestSeq = 0
        updateCachedHubAppliedSeq(0)
        refreshCachedPairedPeers()
        lastObservedRemovedAtMs = 0
        optionalIconAttemptCounts.removeAll()
        manualDownloadSyncKeys.removeAll()
        clearJoinScratchState()
        joinAttempt = nil
        incomingPairRequest = nil
        lastConfig = nil
        applySettings()
        onSyncStatusChanged?()
    }

    /// 被撤销后自动退出空间（串行防重入 + expectedSpaceId 守卫，先关开关再切空空间，100% 保留本地历史）。
    public func leaveAfterRemoval(expectedSpaceId: String? = nil) async {
        guard !isLeavingAfterRemoval else { return }
        if let expectedSpaceId, expectedSpaceId.lowercased() != activeSpaceId.lowercased() { return }
        isLeavingAfterRemoval = true
        defer { isLeavingAfterRemoval = false }
        onLocalDeviceRevoked?()
        try? await leaveCurrentSpace()
    }
}
