import Foundation

// MARK: - Hub v3 连接、WSS 推拉、云端记录解密与云端重置

extension SyncEngine {
    func connectHub() {
        disconnectHub(scheduleReconnect: false)
        let s = settingsProvider()
        guard s.syncEnabled, s.cloudEnabled, !hubEpochStale, let url = URL(string: s.hubUrl), !s.hubUrl.isEmpty else { return }
        let token = currentHubToken()
        guard !token.isEmpty else { return }

        hubGeneration &+= 1
        let gen = hubGeneration
        let expectedSpaceId = activeSpaceId
        do {
            let client = try HubClient(
                baseURL: url, deviceId: deviceId, spaceId: activeSpaceId,
                keyEpoch: activeKeyEpoch, token: token, tlsSpkiPin: s.resolvedHubTlsSpkiPin
            )
            hub = client
            Task {
                do {
                    let health = try await client.fetchHealth()
                    if self.hubGeneration == gen {
                        self.hubServerVersion = health.serverVersion?.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    try await client.updateCurrentDevice(name: deviceName, platform: "macos", appVersion: "3.0.12", spkiPin: identityPin)
                    try await client.connectWebSocket { [weak self] msg in
                        await MainActor.run {
                            guard let self, self.hubGeneration == gen else { return }
                            self.handleHubWSMessage(msg)
                        }
                    }
                } catch HubClientError.http(403, "device_revoked") {
                    if self.hubGeneration == gen {
                        await self.leaveAfterRemoval(expectedSpaceId: expectedSpaceId)
                    }
                } catch HubClientError.http(409, "key_epoch_mismatch") {
                    if self.hubGeneration == gen {
                        self.enterHubEpochStaleState()
                    }
                } catch HubClientError.http(401, let code) {
                    if self.hubGeneration == gen {
                        Self.logger.warning("Hub 凭证校验未通过（\(code, privacy: .public)），不自动退群，等待用户修正配置")
                        self.hubConnected = false
                    }
                } catch {
                    if self.hubGeneration == gen {
                        self.hubConnected = false
                        self.scheduleHubReconnect()
                    }
                }
            }
        } catch {
            hubConnected = false
        }
    }

    func enterHubEpochStaleState() {
        hubEpochStale = true
        disconnectHub(scheduleReconnect: false)
        // 停止继续用旧代次撞 Hub 409，转而唤醒局域网发现等待发起端推送 /lan/v3/key-rotate
        if settingsProvider().lanEnabled {
            startBrowser()
        }
        onSyncStatusChanged?()
    }

    func disconnectHub(scheduleReconnect: Bool) {
        hubGeneration &+= 1
        hubReconnectTask?.cancel(); hubReconnectTask = nil
        let old = hub; hub = nil
        hubConnected = false
        hubServerVersion = nil
        if let old { Task { await old.disconnect() } }
        if scheduleReconnect { scheduleHubReconnect() }
    }

    func scheduleHubReconnect() {
        hubReconnectTask?.cancel()
        let delay = backoffSeconds[min(reconnectDelayIndex, backoffSeconds.count - 1)]
        reconnectDelayIndex = min(reconnectDelayIndex + 1, backoffSeconds.count - 1)
        hubReconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.connectHub()
        }
    }

    func handleHubWSMessage(_ msg: HubWSMessage) {
        switch msg {
        case .hello(let frame):
            hubConnected = true
            reconnectDelayIndex = 0
            hubLatestSeq = frame.latestSeq
            let localGen = (try? db.activeSyncState().spaceResetGeneration) ?? 0
            if frame.spaceResetGeneration > localGen {
                try? db.applyCloudSpaceReset(newGeneration: frame.spaceResetGeneration, latestSeq: frame.latestSeq, prunedThroughSeq: frame.prunedThroughSeq)
            }
            let localRemovedMax = db.listRemovedPeers().map { max($0.removedAtMs, $0.restoredAtMs ?? 0) }.max() ?? 0
            lastObservedRemovedAtMs = max(lastObservedRemovedAtMs, localRemovedMax)
            let hasUnseenRevocation = frame.latestRemovedAtMs > lastObservedRemovedAtMs
            onSyncStatusChanged?()
            if hasUnseenRevocation {
                scheduleSyncPump()
            } else {
                notifyLocalMutation()
            }

        case .changed(let frame):
            hubLatestSeq = max(hubLatestSeq, frame.latestSeq)
            let s = settingsProvider()
            var needRepushFromInline = false
            if !frame.items.isEmpty {
                if let outcome = try? db.applyInboundWireItems(
                    frame.items, sourceTargetId: "hub", keys: keys,
                    autoDownloadMaxBytes: Int64(s.autoDownloadMaxMB) * 1_024 * 1_024
                ) {
                    if let newSpaceName = outcome.updatedSpaceName {
                        activeSpaceName = newSpaceName
                    }
                    needRepushFromInline = outcome.needRepushAny
                    if let newest = outcome.committedItems.filter({ $0.remoteFileState == nil }).max(by: { $0.updatedAt < $1.updatedAt }) {
                        onCommittedRemoteItem?(newest)
                    }
                }
            }
            if needRepushFromInline {
                _ = try? db.preparePendingSnapshots(keys: keys, limit: 32)
            }
            let maxInlineSeq = frame.items.map(\.seq).max()
            let needsPull = db.updateTargetCursor(targetId: "hub") { cursor in
                cursor.applyWSInlineChange(
                    cursorFromSeq: frame.cursorFromSeq, latestSeq: frame.latestSeq,
                    prunedThroughSeq: frame.prunedThroughSeq, maxInlineSeq: maxInlineSeq
                )
            }
            onSyncStatusChanged?()
            if needsPull || needRepushFromInline || frame.latestRemovedAtMs > lastObservedRemovedAtMs {
                scheduleSyncPump()
            }
            scheduleBlobPump()

        case .spaceReset(let frame):
            hubLatestSeq = max(hubLatestSeq, frame.latestSeq)
            try? db.applyCloudSpaceReset(newGeneration: frame.spaceResetGeneration, latestSeq: frame.latestSeq, prunedThroughSeq: frame.prunedThroughSeq)
            onSyncStatusChanged?()

        case .epochCutover:
            enterHubEpochStaleState()

        case .disconnected:
            hubConnected = false
            onSyncStatusChanged?()
            if !hubEpochStale {
                scheduleHubReconnect()
            }
        }
    }

    func syncWithHub() async {
        guard let hub, !hubEpochStale else { return }
        let s = settingsProvider()
        let expectedSpaceId = activeSpaceId
        for _ in 0..<20 {
            let state = try? db.activeSyncState()
            let localGen = state?.spaceResetGeneration ?? 0
            let candidates = db.pendingPushCandidates(targetId: "hub", syncSensitive: s.syncSensitive, limit: 50)
            let readCursor = db.targetCursor(targetId: "hub")
            let pushItems = candidates.map { c in
                WirePushItem(
                    itemKey: c.itemKey, entityKind: c.entityKind, keyEpoch: c.keyEpoch,
                    expectedHubRev: c.hubRev, deleted: c.deleted, protected: c.protected,
                    blobIds: c.blobIds, requiredBlobIds: c.requiredBlobIds,
                    envelope: SyncCrypto.base64UrlEncode(c.envelope), envelopeSHA256: c.envelopeSHA256
                )
            }
            let pullWin = SyncPullWindow(afterSeq: readCursor.syncedSeq, beforeSeq: readCursor.catchupBefore, limit: 50)
            let req = HubSyncRequest(
                spaceId: activeSpaceId, keyEpoch: activeKeyEpoch, deviceId: deviceId,
                deviceName: deviceName, platform: "macos", appVersion: "3.0.12",
                tlsSpkiSha256: identityPin, spaceResetGeneration: localGen,
                pushItems: pushItems, pull: pullWin, removedDevices: db.listRemovedPeers()
            )
            do {
                let resp = try await hub.sync(req)
                hubLatestSeq = max(hubLatestSeq, resp.latestSeq)
                if resp.resetRequired || resp.spaceResetGeneration > localGen {
                    try? db.applyCloudSpaceReset(
                        newGeneration: resp.spaceResetGeneration,
                        latestSeq: resp.latestSeq,
                        prunedThroughSeq: resp.prunedThroughSeq
                    )
                    onSyncStatusChanged?()
                    return
                }
                if !resp.removedDevices.isEmpty {
                    if (try? db.mergeRemovedDevices(resp.removedDevices, localDeviceId: deviceId)) == true {
                        await leaveAfterRemoval(expectedSpaceId: expectedSpaceId)
                        return
                    }
                    let maxRem = resp.removedDevices.map { max($0.removedAtMs, $0.restoredAtMs ?? 0) }.max() ?? 0
                    lastObservedRemovedAtMs = max(lastObservedRemovedAtMs, maxRem)
                }
                // 直接采信 Hub 返回的 latest_removed_at_ms，避免与 WS 帧口径偏差导致每次 WS 降级为 HTTP 拉取
                lastObservedRemovedAtMs = max(lastObservedRemovedAtMs, resp.latestRemovedAtMs)
                let seqMap = Dictionary(uniqueKeysWithValues: candidates.map { ($0.itemKey, $0.localSeq) })
                let reqBlobMap = Dictionary(uniqueKeysWithValues: candidates.map { ($0.itemKey, $0.requiredBlobIds.count) })
                try? db.recordHubSyncAccepted(resp.accepted, pushedSeqByItemKey: seqMap, requiredBlobCountByItemKey: reqBlobMap)
                if !resp.rejected.isEmpty { db.recordHubSyncRejected(resp.rejected) }

                let allInbound = resp.conflicts.map(\.current) + resp.pullItems
                var needRepushFromInbound = false
                var decryptionFailed = false
                if !allInbound.isEmpty {
                    if let outcome = try? db.applyInboundWireItems(
                        allInbound, sourceTargetId: "hub", keys: keys,
                        autoDownloadMaxBytes: Int64(s.autoDownloadMaxMB) * 1_024 * 1_024
                    ) {
                        if let newSpaceName = outcome.updatedSpaceName {
                            activeSpaceName = newSpaceName
                        }
                        needRepushFromInbound = outcome.needRepushAny
                        decryptionFailed = outcome.decryptionFailedAny
                        if let newest = outcome.committedItems.filter({ $0.remoteFileState == nil }).max(by: { $0.updatedAt < $1.updatedAt }) {
                            onCommittedRemoteItem?(newest)
                        }
                    }
                }
                let updatedCursor: SyncWindowCursor = db.updateTargetCursor(targetId: "hub") { cur in
                    cur.applyPullResponse(
                        preWriteLatestSeq: resp.preWriteLatestSeq,
                        prunedThroughSeq: resp.prunedThroughSeq,
                        hasMore: resp.hasMore,
                        nextBeforeSeq: resp.nextBeforeSeq,
                        latestSeq: resp.latestSeq
                    )
                    return cur
                }
                onSyncStatusChanged?()

                if !resp.conflicts.isEmpty || needRepushFromInbound {
                    _ = try? db.preparePendingSnapshots(keys: keys, limit: 32)
                    if decryptionFailed { break }
                    continue
                }
                if updatedCursor.catchupBefore == nil &&
                   updatedCursor.syncedSeq >= resp.latestSeq &&
                   db.pendingPushCandidates(targetId: "hub", syncSensitive: s.syncSensitive, limit: 1).isEmpty {
                    break
                }
            } catch HubClientError.http(403, "device_revoked") {
                await leaveAfterRemoval(expectedSpaceId: expectedSpaceId)
                return
            } catch HubClientError.http(409, "key_epoch_mismatch") {
                enterHubEpochStaleState()
                return
            } catch {
                break
            }
        }
        scheduleBlobPump()
    }

    // MARK: - 云端只读端到端解密记录、配额、重置与测试连接

    /// 优先复用常驻 HubClient（零短命 URLSession 泄漏），仅未连接或校验凭据时新建临时客户端并确保 disconnect。
    private func withHubClient<T>(_ body: (HubClient) async throws -> T) async throws -> T {
        if let active = hub {
            return try await body(active)
        }
        let s = settingsProvider()
        guard let url = URL(string: s.hubUrl), !s.hubUrl.isEmpty else { throw HubClientError.disconnected }
        let temp = try HubClient(
            baseURL: url, deviceId: deviceId, spaceId: activeSpaceId,
            keyEpoch: activeKeyEpoch, token: currentHubToken(), tlsSpkiPin: s.resolvedHubTlsSpkiPin
        )
        defer { Task { await temp.disconnect() } }
        return try await body(temp)
    }

    public func testHubCredentials() async throws -> HubCredentialCheckResult {
        let s = settingsProvider()
        guard let url = URL(string: s.hubUrl), !s.hubUrl.isEmpty else {
            throw HubClientError.insecureURL
        }
        let client = try HubClient(
            baseURL: url, deviceId: deviceId, spaceId: activeSpaceId,
            keyEpoch: activeKeyEpoch, token: currentHubToken(), tlsSpkiPin: s.resolvedHubTlsSpkiPin
        )
        defer { Task { await client.disconnect() } }
        let health = try await client.fetchHealth()
        hubServerVersion = health.serverVersion?.trimmingCharacters(in: .whitespacesAndNewlines)
        try await client.updateCurrentDevice(name: deviceName, platform: "macos", appVersion: "3.0.12", spkiPin: identityPin)
        let devices = try await client.fetchDevices()
        for dev in devices.devices {
            applyPeerDeviceNameIfChanged(deviceId: dev.deviceId, name: dev.deviceName)
        }
        return HubCredentialCheckResult(health: health, devices: devices)
    }

    public func hubDeviceSnapshot() async throws -> HubDevicesResponse {
        let resp = try await withHubClient { client in
            if let health = try? await client.fetchHealth() {
                let ver = health.serverVersion?.trimmingCharacters(in: .whitespacesAndNewlines)
                await MainActor.run { self.hubServerVersion = ver }
            }
            return try await client.fetchDevices()
        }
        for dev in resp.devices {
            applyPeerDeviceNameIfChanged(deviceId: dev.deviceId, name: dev.deviceName)
        }
        return resp
    }

    public func fetchDecryptedCloudRecords(before: Int64? = nil, limit: Int = 30) async throws -> DecryptedCloudRecordsPage {
        let page = try await withHubClient { try await $0.fetchRecords(before: before, limit: limit) }
        var decrypted: [DecryptedCloudRecord] = []
        for rec in page.records {
            guard rec.keyEpoch == activeKeyEpoch,
                  let envData = SyncCrypto.strictBase64UrlDecode(rec.envelope),
                  let plain = try? SyncCrypto.openEnvelope(
                    envelope: envData, encKey: keys.encKey,
                    maximumPlaintextBytes: ProtocolV3.snapshotPlaintextLimit,
                    aadBuilder: { flags in
                        SyncCrypto.itemSnapshotAAD(
                            spaceId: keys.spaceId, keyEpoch: rec.keyEpoch,
                            itemKey: rec.itemKey, entityKind: rec.entityKind,
                            deleted: rec.deleted, protected: rec.protected, flags: flags
                        )
                    }
                  ).0,
                  let snap = try? JSONDecoder.protocolV3.decode(ItemSnapshotPayload.self, from: plain),
                  snap.isPresent, let item = snap.item else { continue }

            let primaryBlob = snap.blobs.first(where: { !$0.optional })
            let imgBlob = primaryBlob?.role == "image" ? primaryBlob : nil
            decrypted.append(DecryptedCloudRecord(
                seq: rec.seq, itemKey: rec.itemKey, syncKey: snap.syncKey,
                kind: item.kind, subKind: item.subKind, summary: item.summary, content: item.content,
                contentDeviceName: item.contentDeviceName, platform: item.platform,
                createdAt: item.createdAt, sizeBytes: item.sizeBytes,
                isSensitive: item.isSensitive, isFavorite: item.isFavorite, isPinned: item.isPinned,
                note: item.note, fileName: primaryBlob?.fileName,
                imageBlobId: imgBlob?.blobId,
                imageBlobAvailable: imgBlob.map { rec.availableBlobIds.contains($0.blobId) } ?? false,
                imagePlaintextSHA256: imgBlob?.plaintextSHA256,
                imageChunkCount: imgBlob?.chunkCount ?? 1
            ))
        }
        return DecryptedCloudRecordsPage(
            records: decrypted, nextBeforeSequence: page.nextBeforeSequence,
            hasMore: page.hasMore, total: page.total
        )
    }

    public func loadCloudRecordImagePreview(_ record: DecryptedCloudRecord) async -> URL? {
        guard let blobId = record.imageBlobId, record.imageBlobAvailable,
              let sha = record.imagePlaintextSHA256 else { return nil }
        let cacheURL = db.dataDir.appendingPathComponent("cloud-cache/\(sha).png")
        if FileManager.default.fileExists(atPath: cacheURL.path) { return cacheURL }
        guard let combined = try? await withHubClient({ client -> Data in
            var buf = Data()
            for idx in 0..<max(1, record.imageChunkCount) {
                let (cipher, _) = try await client.getBlobChunk(blobId: blobId, index: idx)
                let (plain, _) = try SyncCrypto.openEnvelope(
                    envelope: cipher, encKey: keys.encKey,
                    maximumPlaintextBytes: ProtocolV3.blobChunkBytes,
                    aadBuilder: { flags in
                        SyncCrypto.blobChunkAAD(
                            spaceId: keys.spaceId, keyEpoch: activeKeyEpoch,
                            blobId: blobId, chunkIndex: idx, chunkCount: max(1, record.imageChunkCount), flags: flags
                        )
                    }
                )
                buf.append(plain)
            }
            return buf
        }), SyncCrypto.sha256Hex(combined) == sha else { return nil }
        try? combined.write(to: cacheURL, options: .atomic)
        return cacheURL
    }

    public func resetCloudSpace() async throws -> HubSpaceResetResponse {
        let res = try await withHubClient { try await $0.resetSpace() }
        try db.applyCloudSpaceReset(newGeneration: res.spaceResetGeneration, latestSeq: res.latestSeq, prunedThroughSeq: res.prunedThroughSeq)
        onSyncStatusChanged?()
        return res
    }
}
