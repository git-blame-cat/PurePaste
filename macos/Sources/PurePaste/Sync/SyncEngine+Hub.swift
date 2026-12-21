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
        setHubConnectionState(.connecting)
        do {
            let client = try HubClient(
                baseURL: url, deviceId: deviceId, spaceId: activeSpaceId,
                keyEpoch: activeKeyEpoch, token: token, tlsSpkiPin: s.resolvedHubTlsSpkiPin
            )
            hubConnectTask = Task { [weak self] in
                do {
                    let health = try await client.fetchHealth()
                    guard let self, self.hubGeneration == gen else {
                        await client.disconnect()
                        return
                    }
                    self.hubServerVersion = health.serverVersion?.trimmingCharacters(in: .whitespacesAndNewlines)
                    try await client.updateCurrentDevice(name: self.deviceName, platform: "macos", appVersion: UpdateClient.currentAppVersion, spkiPin: self.identityPin)
                    guard self.hubGeneration == gen else {
                        await client.disconnect()
                        return
                    }
                    // 仅在网络、TLS 与鉴权校验均通过后对外暴露有效 hub，避免后台同步泵拿着未就绪客户端空撞
                    self.hub = client
                    try await client.connectWebSocket { [weak self] msg in
                        await MainActor.run {
                            guard let self, self.hubGeneration == gen else { return }
                            self.handleHubWSMessage(msg)
                        }
                    }
                } catch HubClientError.http(403, "device_revoked") {
                    await client.disconnect()
                    if let self, self.hubGeneration == gen {
                        await self.leaveAfterRemoval(expectedSpaceId: expectedSpaceId)
                    }
                } catch HubClientError.http(409, "key_epoch_mismatch") {
                    await client.disconnect()
                    if let self, self.hubGeneration == gen {
                        self.enterHubEpochStaleState()
                    }
                } catch HubClientError.http(401, let code) {
                    await client.disconnect()
                    if let self, self.hubGeneration == gen {
                        Self.logger.warning("Hub 凭证校验未通过（\(code, privacy: .public)），不自动退群，等待用户修正配置")
                        self.disconnectHub(scheduleReconnect: false)
                    }
                } catch {
                    await client.disconnect()
                    if let self, self.hubGeneration == gen {
                        self.disconnectHub(scheduleReconnect: true)
                    }
                }
            }
        } catch {
            setHubConnectionState(.disconnected)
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
        hubConnectTask?.cancel(); hubConnectTask = nil
        hubReconnectTask?.cancel(); hubReconnectTask = nil
        let old = hub; hub = nil
        setHubConnectionState(.disconnected)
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
            setHubConnectionState(.connected)
            reconnectDelayIndex = 0
            hubLatestSeq = frame.latestSeq
            let database = db
            Task { @MainActor [weak self] in
                let (localRemovedMax, appliedSeq, rewound) = await Task.detached(priority: .userInitiated) { () -> (Int64, Int64, Bool) in
                    let localGen = (try? database.activeSyncState().spaceResetGeneration) ?? 0
                    if frame.spaceResetGeneration > localGen {
                        try? database.applyCloudSpaceReset(
                            newGeneration: frame.spaceResetGeneration,
                            latestSeq: frame.latestSeq,
                            prunedThroughSeq: frame.prunedThroughSeq
                        )
                    }
                    // 若云端建库/换库导致 latestSeq 低于本地游标，立即复位游标并触发全量补拉
                    let rewound = database.updateTargetCursor(targetId: "hub") { cur in
                        cur.rewindIfRegressed(remoteLatestSeq: frame.latestSeq, prunedThroughSeq: frame.prunedThroughSeq)
                    }
                    let removedMax = database.listRemovedPeers().map { max($0.removedAtMs, $0.restoredAtMs ?? 0) }.max() ?? 0
                    return (removedMax, database.hubCursor().applied, rewound)
                }.value
                guard let self else { return }
                self.updateCachedHubAppliedSeq(appliedSeq)
                self.lastObservedRemovedAtMs = max(self.lastObservedRemovedAtMs, localRemovedMax)
                let hasUnseenRevocation = frame.latestRemovedAtMs > self.lastObservedRemovedAtMs
                self.onSyncStatusChanged?()
                if rewound || hasUnseenRevocation {
                    self.scheduleHubPump()
                } else {
                    self.notifyLocalMutation()
                }
            }

        case .changed(let frame):
            hubLatestSeq = frame.latestSeq
            let s = settingsProvider()
            let database = db
            let currentKeys = keys
            let maxBytes = Int64(s.autoDownloadMaxMB) * 1_024 * 1_024
            Task { @MainActor [weak self] in
                let result = await Task.detached(priority: .userInitiated) { () -> (InboundSyncApplyOutcome?, Bool, Int64) in
                    var outcome: InboundSyncApplyOutcome?
                    if !frame.items.isEmpty {
                        outcome = try? database.applyInboundWireItems(
                            frame.items, sourceTargetId: "hub", keys: currentKeys,
                            autoDownloadMaxBytes: maxBytes
                        )
                    }
                    if outcome?.needRepushAny == true {
                        _ = try? database.preparePendingSnapshots(keys: currentKeys, limit: 32)
                    }
                    let maxInlineSeq = frame.items.map(\.seq).max()
                    let needsPull = database.updateTargetCursor(targetId: "hub") { cursor in
                        cursor.applyWSInlineChange(
                            cursorFromSeq: frame.cursorFromSeq, latestSeq: frame.latestSeq,
                            prunedThroughSeq: frame.prunedThroughSeq, maxInlineSeq: maxInlineSeq
                        )
                    }
                    return (outcome, needsPull, database.hubCursor().applied)
                }.value
                guard let self else { return }
                let (outcome, needsPull, appliedSeq) = result
                self.updateCachedHubAppliedSeq(appliedSeq)
                if let newSpaceName = outcome?.updatedSpaceName {
                    self.activeSpaceName = newSpaceName
                }
                if outcome?.peersChanged == true {
                    self.handlePeersDiscoveredOrUpdated()
                }
                if let newest = outcome?.committedItems.filter({ $0.remoteFileState == nil }).max(by: { $0.updatedAt < $1.updatedAt }) {
                    self.onCommittedRemoteItem?(newest)
                }
                self.onSyncStatusChanged?()
                if needsPull || outcome?.needRepushAny == true || frame.latestRemovedAtMs > self.lastObservedRemovedAtMs {
                    self.scheduleHubPump()
                }
                if outcome?.needRepushAny == true {
                    self.scheduleLanPump()
                }
                self.scheduleBlobPump()
            }

        case .spaceReset(let frame):
            hubLatestSeq = max(hubLatestSeq, frame.latestSeq)
            let database = db
            Task { @MainActor [weak self] in
                let appliedSeq = await Task.detached(priority: .userInitiated) { () -> Int64 in
                    try? database.applyCloudSpaceReset(
                        newGeneration: frame.spaceResetGeneration,
                        latestSeq: frame.latestSeq,
                        prunedThroughSeq: frame.prunedThroughSeq
                    )
                    return database.hubCursor().applied
                }.value
                guard let self else { return }
                self.updateCachedHubAppliedSeq(appliedSeq)
                self.onSyncStatusChanged?()
            }

        case .epochCutover:
            enterHubEpochStaleState()

        case .disconnected:
            setHubConnectionState(.disconnected)
            onSyncStatusChanged?()
            if !hubEpochStale {
                scheduleHubReconnect()
            }
        }
    }

    private struct HubSyncContext: Sendable {
        let hub: HubClient
        let db: Database
        let keys: DerivedKeys
        let spaceId: String
        let keyEpoch: Int
        let deviceId: String
        let deviceName: String
        let identityPin: String
        let appVersion: String
        let syncSensitive: Bool
        let autoDownloadMaxBytes: Int64
        let hubSupportsMemberEntity: Bool
    }

    private enum HubSyncRoundResult: Sendable {
        case stop
        case spaceReset(latestSeq: Int64, appliedSeq: Int64)
        case revokedSelf
        case epochStale
        case roundDone(
            latestSeq: Int64,
            appliedSeq: Int64,
            maxRemovedAtMs: Int64,
            updatedSpaceName: String?,
            newestCommitted: ClipboardItem?,
            needRepushAny: Bool,
            peersChanged: Bool,
            continueLoop: Bool
        )
    }

    /// 独立云端同步排空：全轮 DB 读写、加密/解密与 HTTP 通信在 nonisolated 后台执行，仅在每轮结束回写极轻量 UI 状态。
    func syncWithHub() async {
        guard let hub, !hubEpochStale else { return }
        let s = settingsProvider()
        let expectedSpaceId = activeSpaceId
        let hubSupportsMemberEntity = await hub.supportsMemberEntity
        let ctx = HubSyncContext(
            hub: hub,
            db: db,
            keys: keys,
            spaceId: activeSpaceId,
            keyEpoch: activeKeyEpoch,
            deviceId: deviceId,
            deviceName: deviceName,
            identityPin: identityPin,
            appVersion: UpdateClient.currentAppVersion,
            syncSensitive: s.syncSensitive,
            autoDownloadMaxBytes: Int64(s.autoDownloadMaxMB) * 1_024 * 1_024,
            hubSupportsMemberEntity: hubSupportsMemberEntity
        )

        for _ in 0..<20 {
            guard self.hub === ctx.hub, !hubEpochStale else { return }
            let result = await Self.executeHubSyncRoundOffMain(ctx: ctx)
            switch result {
            case .stop:
                scheduleBlobPump()
                return
            case .spaceReset(let latestSeq, let appliedSeq):
                hubLatestSeq = max(hubLatestSeq, latestSeq)
                updateCachedHubAppliedSeq(appliedSeq)
                onSyncStatusChanged?()
                return
            case .revokedSelf:
                await leaveAfterRemoval(expectedSpaceId: expectedSpaceId)
                return
            case .epochStale:
                enterHubEpochStaleState()
                return
            case .roundDone(let latestSeq, let appliedSeq, let maxRemovedAtMs, let newSpaceName, let newest, let needRepushAny, let peersChanged, let continueLoop):
                hubLatestSeq = latestSeq
                lastObservedRemovedAtMs = max(lastObservedRemovedAtMs, maxRemovedAtMs)
                updateCachedHubAppliedSeq(appliedSeq)
                if let newSpaceName { activeSpaceName = newSpaceName }
                if let newest { onCommittedRemoteItem?(newest) }
                if peersChanged {
                    handlePeersDiscoveredOrUpdated()
                } else if needRepushAny {
                    scheduleLanPump()
                }
                onSyncStatusChanged?()
                if !continueLoop {
                    scheduleBlobPump()
                    return
                }
            }
        }
        scheduleBlobPump()
    }

    nonisolated private static func executeHubSyncRoundOffMain(ctx: HubSyncContext) async -> HubSyncRoundResult {
        let localGen = (try? ctx.db.activeSyncState().spaceResetGeneration) ?? 0
        let candidates = ctx.db.pendingPushCandidates(
            targetId: "hub", syncSensitive: ctx.syncSensitive, limit: 50, includeMembers: ctx.hubSupportsMemberEntity
        )
        let readCursor = ctx.db.targetCursor(targetId: "hub")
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
            spaceId: ctx.spaceId, keyEpoch: ctx.keyEpoch, deviceId: ctx.deviceId,
            deviceName: ctx.deviceName, platform: "macos", appVersion: ctx.appVersion,
            tlsSpkiSha256: ctx.identityPin, spaceResetGeneration: localGen,
            pushItems: pushItems, pull: pullWin, removedDevices: ctx.db.listRemovedPeers()
        )

        do {
            let resp = try await ctx.hub.sync(req)
            if resp.resetRequired || resp.spaceResetGeneration > localGen {
                try? ctx.db.applyCloudSpaceReset(
                    newGeneration: resp.spaceResetGeneration,
                    latestSeq: resp.latestSeq,
                    prunedThroughSeq: resp.prunedThroughSeq
                )
                return .spaceReset(latestSeq: resp.latestSeq, appliedSeq: ctx.db.hubCursor().applied)
            }

            var maxRem: Int64 = resp.latestRemovedAtMs
            if !resp.removedDevices.isEmpty {
                if (try? ctx.db.mergeRemovedDevices(resp.removedDevices, localDeviceId: ctx.deviceId)) == true {
                    return .revokedSelf
                }
                let batchMax = resp.removedDevices.map { max($0.removedAtMs, $0.restoredAtMs ?? 0) }.max() ?? 0
                maxRem = max(maxRem, batchMax)
            }
            let seqMap = Dictionary(uniqueKeysWithValues: candidates.map { ($0.itemKey, $0.localSeq) })
            let reqBlobMap = Dictionary(uniqueKeysWithValues: candidates.map { ($0.itemKey, $0.requiredBlobIds.count) })
            try? ctx.db.recordHubSyncAccepted(resp.accepted, pushedSeqByItemKey: seqMap, requiredBlobCountByItemKey: reqBlobMap)
            if !resp.rejected.isEmpty { ctx.db.recordHubSyncRejected(resp.rejected) }

            let allInbound = resp.conflicts.map(\.current) + resp.pullItems
            var outcome: InboundSyncApplyOutcome?
            if !allInbound.isEmpty {
                outcome = try? ctx.db.applyInboundWireItems(
                    allInbound, sourceTargetId: "hub", keys: ctx.keys,
                    autoDownloadMaxBytes: ctx.autoDownloadMaxBytes
                )
            }
            let (updatedCursor, rewound): (SyncWindowCursor, Bool) = ctx.db.updateTargetCursor(targetId: "hub") { cur in
                let didRewind = cur.applyPullResponse(
                    preWriteLatestSeq: resp.preWriteLatestSeq,
                    prunedThroughSeq: resp.prunedThroughSeq,
                    hasMore: resp.hasMore,
                    nextBeforeSeq: resp.nextBeforeSeq,
                    latestSeq: resp.latestSeq
                )
                return (cur, didRewind)
            }
            if !resp.conflicts.isEmpty || outcome?.needRepushAny == true {
                _ = try? ctx.db.preparePendingSnapshots(keys: ctx.keys, limit: 32)
            }
            let hasMorePush = !ctx.db.pendingPushCandidates(
                targetId: "hub", syncSensitive: ctx.syncSensitive, limit: 1, includeMembers: ctx.hubSupportsMemberEntity
            ).isEmpty
            let shouldContinue: Bool
            if rewound {
                shouldContinue = true
            } else if !resp.conflicts.isEmpty || outcome?.needRepushAny == true {
                shouldContinue = outcome?.decryptionFailedAny != true
            } else {
                shouldContinue = !(updatedCursor.catchupBefore == nil && updatedCursor.syncedSeq >= resp.latestSeq && !hasMorePush)
            }
            let newest = outcome?.committedItems.filter({ $0.remoteFileState == nil }).max(by: { $0.updatedAt < $1.updatedAt })
            return .roundDone(
                latestSeq: resp.latestSeq,
                appliedSeq: updatedCursor.syncedSeq,
                maxRemovedAtMs: maxRem,
                updatedSpaceName: outcome?.updatedSpaceName,
                newestCommitted: newest,
                needRepushAny: outcome?.needRepushAny == true,
                peersChanged: outcome?.peersChanged == true,
                continueLoop: shouldContinue
            )
        } catch HubClientError.http(403, "device_revoked") {
            return .revokedSelf
        } catch HubClientError.http(409, "key_epoch_mismatch") {
            return .epochStale
        } catch {
            return .stop
        }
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

    func testHubCredentials() async throws -> HubCredentialCheckResult {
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
        try await client.updateCurrentDevice(name: deviceName, platform: "macos", appVersion: UpdateClient.currentAppVersion, spkiPin: identityPin)
        let devices = try await client.fetchDevices()
        for dev in devices.devices {
            applyPeerDeviceNameIfChanged(deviceId: dev.deviceId, name: dev.deviceName)
        }
        return HubCredentialCheckResult(health: health, devices: devices)
    }

    func hubDeviceSnapshot() async throws -> HubDevicesResponse {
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

    func fetchDecryptedCloudRecords(before: Int64? = nil, limit: Int = 30) async throws -> DecryptedCloudRecordsPage {
        let page = try await withHubClient { try await $0.fetchRecords(before: before, limit: limit) }
        let expectedEpoch = activeKeyEpoch
        let currentKeys = keys
        let decrypted = await Task.detached(priority: .userInitiated) { () -> [DecryptedCloudRecord] in
            var result: [DecryptedCloudRecord] = []
            result.reserveCapacity(page.records.count)
            for rec in page.records {
                guard rec.keyEpoch == expectedEpoch,
                      let envData = SyncCrypto.strictBase64UrlDecode(rec.envelope),
                      let plain = try? SyncCrypto.openEnvelope(
                        envelope: envData, encKey: currentKeys.encKey,
                        maximumPlaintextBytes: ProtocolV3.snapshotPlaintextLimit,
                        aadBuilder: { flags in
                            SyncCrypto.itemSnapshotAAD(
                                spaceId: currentKeys.spaceId, keyEpoch: rec.keyEpoch,
                                itemKey: rec.itemKey, entityKind: rec.entityKind,
                                deleted: rec.deleted, protected: rec.protected, flags: flags
                            )
                        }
                      ).0,
                      let snap = try? JSONDecoder.protocolV3.decode(ItemSnapshotPayload.self, from: plain),
                      snap.isPresent, let item = snap.item else { continue }

                let primaryBlob = snap.blobs.first(where: { !$0.optional })
                let imgBlob = primaryBlob?.role == "image" ? primaryBlob : nil
                result.append(DecryptedCloudRecord(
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
            return result
        }.value
        return DecryptedCloudRecordsPage(
            records: decrypted, nextBeforeSequence: page.nextBeforeSequence,
            hasMore: page.hasMore, total: page.total
        )
    }

    func loadCloudRecordImagePreview(_ record: DecryptedCloudRecord) async -> URL? {
        guard let blobId = record.imageBlobId, record.imageBlobAvailable,
              let sha = record.imagePlaintextSHA256 else { return nil }
        let cacheURL = db.dataDir.appendingPathComponent("cloud-cache/\(sha).png")
        if FileManager.default.fileExists(atPath: cacheURL.path) { return cacheURL }
        let currentKeys = keys
        let epoch = activeKeyEpoch
        let totalChunks = max(1, record.imageChunkCount)
        guard let chunks = try? await withHubClient({ client -> [Data] in
            var raw: [Data] = []
            raw.reserveCapacity(totalChunks)
            for idx in 0..<totalChunks {
                let (cipher, _) = try await client.getBlobChunk(blobId: blobId, index: idx)
                raw.append(cipher)
            }
            return raw
        }) else { return nil }
        return await Task.detached(priority: .utility) { () -> URL? in
            var buf = Data()
            for (idx, cipher) in chunks.enumerated() {
                guard let (plain, _) = try? SyncCrypto.openEnvelope(
                    envelope: cipher, encKey: currentKeys.encKey,
                    maximumPlaintextBytes: ProtocolV3.blobChunkBytes,
                    aadBuilder: { flags in
                        SyncCrypto.blobChunkAAD(
                            spaceId: currentKeys.spaceId, keyEpoch: epoch,
                            blobId: blobId, chunkIndex: idx, chunkCount: totalChunks, flags: flags
                        )
                    }
                ) else { return nil }
                buf.append(plain)
            }
            guard SyncCrypto.sha256Hex(buf) == sha else { return nil }
            try? buf.write(to: cacheURL, options: .atomic)
            return cacheURL
        }.value
    }

    func resetCloudSpace() async throws -> HubSpaceResetResponse {
        let res = try await withHubClient { try await $0.resetSpace() }
        try db.applyCloudSpaceReset(newGeneration: res.spaceResetGeneration, latestSeq: res.latestSeq, prunedThroughSeq: res.prunedThroughSeq)
        updateCachedHubAppliedSeq(db.hubCursor().applied)
        onSyncStatusChanged?()
        return res
    }
}
