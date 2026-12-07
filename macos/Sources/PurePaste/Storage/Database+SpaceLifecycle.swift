import Foundation
import SQLite3

// MARK: - 空间生命周期、统一空间索引重建、配对提交、密钥轮换幂等与云端重置

struct PersistedPendingRotation: Codable, Sendable {
    let rotationId: String
    let spaceId: String
    let fromEpoch: Int
    let toEpoch: Int
    let requestBodyBase64: String
    var pendingPeerIds: [String]
}

struct PersistedPendingPairConfirm: Codable, Sendable {
    let requestId: String
    let spaceId: String
    let approverDeviceId: String
    let approverHost: String?
    let approverPort: Int
    let approverPin: String
    let confirmBodyBase64: String
    let expiresAtMs: Int64
}

extension Database {
    func loadOrCreateLocalSyncState(spaceName: String) throws -> ActiveSyncState {
        try writeQueue.sync {
            var state = try readSyncStateUnlocked()
            if state.spaceId.isEmpty || state.keyEpoch < 1 {
                try exec(
                    "UPDATE sync_state SET space_id=?,space_name=?,key_epoch=1,updated_at=? WHERE singleton_id=1;",
                    [.text(SyncCrypto.uuidV7()), .text(spaceName), .text(Self.timestamp(Date()))]
                )
                state = try readSyncStateUnlocked()
            }
            return state
        }
    }

    func activeSyncState() throws -> ActiveSyncState {
        try writeQueue.sync { try readSyncStateUnlocked() }
    }

    /// 更新当前同步空间的显示名称（上限 80 字符），并写入 `entity_kind = 'space'` 快照元数据触发全链端到端加密同步。
    func updateSpaceName(_ spaceName: String, deviceId: String, keys: DerivedKeys) throws -> ActiveSyncState {
        try writeQueue.sync {
            try transaction {
                let clean = String(spaceName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
                let effective = clean.isEmpty ? "我的同步空间" : clean
                let now = Self.timestamp(Date())
                let state = try readSyncStateUnlocked()
                try exec("UPDATE sync_state SET space_name=?, updated_at=? WHERE singleton_id=1;", [.text(effective), .text(now)])
                let sid = state.spaceId.lowercased()
                if !sid.isEmpty {
                    let syncKey = SyncCrypto.spaceSyncKey(spaceId: sid)
                    let itemKey = SyncCrypto.itemKey(syncKey: syncKey, itemKeySecret: keys.itemKeySecret)
                    let lamport = try nextLamportUnlocked()
                    let localSeq = try nextLocalSeqUnlocked()
                    let devId = deviceId.lowercased()
                    try exec("""
                    INSERT INTO sync_items(
                        sync_key,entity_kind,item_id,item_key,origin,is_present,is_sensitive,is_protected,
                        content_ver_seq,content_ver_device,presence_ver_seq,presence_ver_device,
                        local_seq,hub_rev,payload_updated_at_ms,prep_state,prep_error,history_backfill,sync_eligible,updated_at
                    ) VALUES(?,'space',?,?,'local',1,0,1,?,?,?,?,?,0,?,'pending_state',NULL,0,1,?)
                    ON CONFLICT(sync_key) DO UPDATE SET
                        item_id=excluded.item_id, item_key=excluded.item_key,
                        is_present=1, is_sensitive=0, is_protected=1,
                        content_ver_seq=excluded.content_ver_seq, content_ver_device=excluded.content_ver_device,
                        presence_ver_seq=excluded.presence_ver_seq, presence_ver_device=excluded.presence_ver_device,
                        local_seq=excluded.local_seq, payload_updated_at_ms=excluded.payload_updated_at_ms,
                        prep_state='pending_state', prep_error=NULL, history_backfill=0, sync_eligible=1,
                        updated_at=excluded.updated_at;
                    """, [
                        .text(syncKey), .text(sid), .text(itemKey),
                        .int64(lamport), .text(devId), .int64(lamport), .text(devId),
                        .int64(localSeq), .int64(Self.nowMs()), .text(now)
                    ])
                }
            }
            return try readSyncStateUnlocked()
        }
    }

    func hubCursor() -> (observed: Int64, applied: Int64, minimum: Int64) {
        readQueue.sync {
            let c = readTargetCursorUnlocked(targetId: "hub", on: readDB)
            return (max(c.syncedSeq, c.windowHigh), c.syncedSeq, 0)
        }
    }

    func targetCursor(targetId: String) -> SyncWindowCursor {
        readQueue.sync { readTargetCursorUnlocked(targetId: targetId, on: readDB) }
    }

    func saveTargetCursor(targetId: String, cursor: SyncWindowCursor) {
        writeQueue.sync {
            try? upsertTargetCursorUnlocked(targetId: targetId, cursor: cursor)
        }
    }

    /// 原子读-改-写游标，消除 WS 内联推进与 HTTP 同步响应之间的并发覆写倒退。
    @discardableResult
    func updateTargetCursor<T>(targetId: String, _ mutate: (inout SyncWindowCursor) -> T) -> T {
        writeQueue.sync {
            var cursor = readTargetCursorUnlocked(targetId: targetId, on: writeDB)
            let result = mutate(&cursor)
            try? upsertTargetCursorUnlocked(targetId: targetId, cursor: cursor)
            return result
        }
    }

    func listSyncPeers(includeRevoked: Bool = false) -> [StoredSyncPeer] {
        readQueue.sync {
            query("""
            SELECT p.device_id,p.device_name,p.platform,p.tls_spki_sha256,p.authenticated_epoch,
                   p.lan_host,p.lan_port,p.last_seen_at,r.removed_at_ms,r.restored_at_ms
            FROM sync_peers p
            LEFT JOIN sync_removed_peers r ON r.device_id=p.device_id
            ORDER BY p.device_name, p.device_id;
            """, on: readDB) { r in
                StoredSyncPeer(
                    deviceId: r.text(0), deviceName: r.text(1),
                    platform: r.text(2), tlsSPKISHA256: r.text(3),
                    authenticatedEpoch: r.int(4),
                    lanHost: r.optText(5), lanPort: r.optInt(6),
                    lastSeenAt: r.optText(7).flatMap(Self.parseTimestamp),
                    revokedAtMs: r.optInt64(8), restoredAtMs: r.optInt64(9)
                )
            }.filter { includeRevoked || !$0.isActivelyRevoked }
        }
    }

    func upsertSyncPeer(_ peer: StoredSyncPeer) throws {
        try writeQueue.sync {
            try transaction { try upsertSyncPeerUnlocked(peer) }
        }
    }

    func refreshPeerRoute(deviceId: String, host: String?, port: Int) throws {
        guard (1...65535).contains(port) else { return }
        try writeQueue.sync {
            try exec(
                "UPDATE sync_peers SET lan_host=COALESCE(?,lan_host), lan_port=?, last_seen_at=? WHERE device_id=?;",
                [.opt(host), .int(port), .text(Self.timestamp(Date())), .text(deviceId.lowercased())]
            )
        }
    }

    /// 收到对端最新设备名（mDNS / LAN 同步 / Hub 设备列表）时更新本地已配对设备显示名。
    @discardableResult
    func updatePeerDeviceName(deviceId: String, deviceName: String) -> Bool {
        let trimmed = String(deviceName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        guard !trimmed.isEmpty else { return false }
        return writeQueue.sync {
            execChanges(
                "UPDATE sync_peers SET device_name=? WHERE device_id=? AND device_name<>?;",
                [.text(trimmed), .text(deviceId.lowercased()), .text(trimmed)]
            ) > 0
        }
    }

    func listRemovedPeers() -> [RemovedDeviceRecord] {
        readQueue.sync {
            query("SELECT device_id,tls_spki_sha256,removed_at_ms,restored_at_ms FROM sync_removed_peers;", on: readDB) { r in
                RemovedDeviceRecord(deviceId: r.text(0), tlsSpkiSha256: r.optText(1), removedAtMs: r.int64(2), restoredAtMs: r.optInt64(3))
            }
        }
    }

    func isDeviceActivelyRevoked(_ deviceId: String) -> Bool {
        readQueue.sync {
            guard let (rem, rest) = queryOne(
                "SELECT removed_at_ms,restored_at_ms FROM sync_removed_peers WHERE device_id=?;",
                [.text(deviceId.lowercased())], on: readDB, { ($0.int64(0), $0.optInt64(1)) }
            ) else { return false }
            return rem > 0 && (rest == nil || rem > rest!)
        }
    }

    func setPeerRevoked(deviceId: String, spki: String?, revoked: Bool) throws {
        try writeQueue.sync {
            try transaction {
                let nowMs = Self.nowMs()
                let now = Self.timestamp(Date())
                let lowerId = deviceId.lowercased()
                if revoked {
                    try exec("""
                    INSERT INTO sync_removed_peers(device_id,tls_spki_sha256,removed_at_ms,restored_at_ms,updated_at)
                    VALUES(?,?,?,NULL,?)
                    ON CONFLICT(device_id) DO UPDATE SET
                        removed_at_ms=MAX(removed_at_ms, MAX(COALESCE(restored_at_ms,0)+1, excluded.removed_at_ms)),
                        tls_spki_sha256=COALESCE(excluded.tls_spki_sha256, tls_spki_sha256),
                        updated_at=excluded.updated_at;
                    """, [.text(lowerId), .opt(spki), .int64(nowMs), .text(now)])
                } else {
                    try exec("""
                    UPDATE sync_removed_peers SET
                        restored_at_ms=MAX(COALESCE(restored_at_ms,0), MAX(removed_at_ms+1, ?)),
                        updated_at=?
                    WHERE device_id=?;
                    """, [.int64(nowMs), .text(now), .text(lowerId)])
                }
            }
        }
    }

    /// 合并远端 removed_devices CRDT；返回本机是否已被撤销。
    @discardableResult
    func mergeRemovedDevices(_ incoming: [RemovedDeviceRecord], localDeviceId: String) throws -> Bool {
        try writeQueue.sync {
            var localRevoked = false
            try transaction {
                localRevoked = try mergeRemovedDevicesUnlocked(incoming, localDeviceId: localDeviceId)
            }
            return localRevoked
        }
    }

    // MARK: - 空间切换、重置与 Epoch Cutover（统一单事务重建 item_key + blob_id 并清除旧墓碑）

    /// 唯一空间索引重建事务：清空旧目标/游标/密文/旧墓碑，并按新密钥重算全部 item_key 与 blob_id。
    func rebuildSpaceIndexUnlocked(newKeys: DerivedKeys, clearPeers: Bool, now: String) throws {
        try executeScript("""
        DELETE FROM sync_item_targets;
        DELETE FROM sync_target_cursors;
        DELETE FROM sync_item_payloads;
        DELETE FROM sync_items WHERE is_present=0;
        """, on: writeDB)
        if clearPeers {
            try executeScript("""
            DELETE FROM sync_items WHERE entity_kind='space';
            DELETE FROM sync_peers;
            DELETE FROM sync_removed_peers;
            """, on: writeDB)
        }

        // 重算所有 Blob 的新纪元 blob_id：先写入新 sync_blobs，再重建 sync_item_blobs，最后回收旧孤立 sync_blobs
        let existingBlobs = query("""
        SELECT b.sync_key,b.blob_id,b.role,b.optional,sb.plaintext_sha256,sb.chunk_hashes_json,
               sb.plaintext_bytes,sb.ciphertext_bytes,sb.chunk_size,sb.chunk_count,b.is_zip,b.file_name,
               b.local_path,sb.cloud_available,b.local_available
        FROM sync_item_blobs b
        JOIN sync_blobs sb ON sb.blob_id=b.blob_id;
        """, on: writeDB, readSyncBlobRow)
        try executeScript("DELETE FROM sync_item_blobs;", on: writeDB)
        for b in existingBlobs {
            if let newBlobId = try? SyncCrypto.blobId(plaintextSHA256Hex: b.plaintextSHA256, blobIdKey: newKeys.blobIdKey) {
                let rebuilt = StoredSyncBlob(
                    syncKey: b.syncKey, blobId: newBlobId, role: b.role, optional: b.optional,
                    plaintextSHA256: b.plaintextSHA256, chunkHashes: b.chunkHashes,
                    plaintextBytes: b.plaintextBytes, ciphertextBytes: b.ciphertextBytes,
                    chunkSize: b.chunkSize, chunkCount: b.chunkCount, isZip: b.isZip,
                    fileName: b.fileName, localPath: b.localPath,
                    cloudAvailable: false, localAvailable: b.localAvailable
                )
                try upsertSyncBlobUnlocked(rebuilt, syncKey: b.syncKey, authoritativeCloud: true, now: now)
            }
        }
        try pruneUnreferencedBlobsUnlocked()

        // 仅重封已定型条目，绝不强行把未定型草稿（pending_content 或 item_key 为空的失败草稿）送进封包
        let liveKeys = try queryThrowing("""
        SELECT sync_key FROM sync_items
        WHERE prep_state <> 'pending_content'
          AND NOT (prep_state = 'failed' AND item_key IS NULL);
        """, on: writeDB) { $0.text(0) }
        for sk in liveKeys {
            let ik = SyncCrypto.itemKey(syncKey: sk, itemKeySecret: newKeys.itemKeySecret)
            let localSeq = try nextLocalSeqUnlocked()
            try exec(
                "UPDATE sync_items SET item_key=?, hub_rev=0, local_seq=?, prep_state='pending_state', prep_error=NULL, updated_at=? WHERE sync_key=?;",
                [.text(ik), .int64(localSeq), .text(now), .text(sk)]
            )
        }
    }

    func commitPairingBootstrap(
        bootstrap: PairBootstrapPayload,
        newKeys: DerivedKeys,
        approverHost: String?,
        approverPort: Int?
    ) throws -> ActiveSyncState {
        try writeQueue.sync {
            try transaction {
                let now = Self.timestamp(Date())
                try exec(
                    "UPDATE sync_state SET space_id=?, space_name=?, key_epoch=?, space_reset_generation=0, updated_at=? WHERE singleton_id=1;",
                    [.text(bootstrap.spaceId.lowercased()), .text(bootstrap.spaceName), .int(bootstrap.keyEpoch), .text(now)]
                )
                try rebuildSpaceIndexUnlocked(newKeys: newKeys, clearPeers: true, now: now)
                try upsertSyncPeerUnlocked(StoredSyncPeer(
                    deviceId: bootstrap.approverDeviceId.lowercased(),
                    deviceName: bootstrap.approverDeviceName,
                    platform: bootstrap.approverPlatform,
                    tlsSPKISHA256: bootstrap.approverTLSSPKISHA256,
                    authenticatedEpoch: bootstrap.keyEpoch,
                    lanHost: approverHost, lanPort: approverPort, lastSeenAt: Date(),
                    revokedAtMs: nil, restoredAtMs: nil
                ))
            }
            return try readSyncStateUnlocked()
        }
    }

    func resetToFreshLocalSpace(spaceId: String, spaceName: String, newKeys: DerivedKeys) throws -> ActiveSyncState {
        try writeQueue.sync {
            try transaction {
                let now = Self.timestamp(Date())
                try exec(
                    "UPDATE sync_state SET space_id=?, space_name=?, key_epoch=1, space_reset_generation=0, updated_at=? WHERE singleton_id=1;",
                    [.text(spaceId.lowercased()), .text(spaceName), .text(now)]
                )
                try rebuildSpaceIndexUnlocked(newKeys: newKeys, clearPeers: true, now: now)
            }
            return try readSyncStateUnlocked()
        }
    }

    /// Epoch Cutover：单事务切换新 epoch、清空旧目标/游标/密文/旧墓碑并重算 item_key 与 blob_id（保留 space_reset_generation）。
    func applyEpochCutover(toEpoch: Int, newKeys: DerivedKeys) throws {
        try writeQueue.sync {
            try transaction {
                let now = Self.timestamp(Date())
                try exec("UPDATE sync_state SET key_epoch=?, updated_at=? WHERE singleton_id=1;", [.int(toEpoch), .text(now)])
                try rebuildSpaceIndexUnlocked(newKeys: newKeys, clearPeers: false, now: now)
                try exec("UPDATE sync_peers SET authenticated_epoch=?;", [.int(toEpoch)])
            }
        }
    }

    /// 响应 Hub 云端空间重置：清零 cloud_available，并将既有条目 hub 目标标为 confirmed='none', pushed_local_seq=sync_items.local_seq，
    /// 推进 hub 游标至 max(latestSeq, prunedThroughSeq)。
    func applyCloudSpaceReset(newGeneration: Int64, latestSeq: Int64, prunedThroughSeq: Int64) throws {
        try writeQueue.sync {
            try transaction {
                let now = Self.timestamp(Date())
                try exec("UPDATE sync_state SET space_reset_generation=MAX(space_reset_generation,?), updated_at=? WHERE singleton_id=1;", [.int64(newGeneration), .text(now)])
                try exec("UPDATE sync_blobs SET cloud_available=0, updated_at=?;", [.text(now)])
                try executeScript("UPDATE sync_items SET hub_rev=0;", on: writeDB)
                try exec("""
                INSERT INTO sync_item_targets(sync_key,target_id,confirmed_content,pushed_local_seq,remote_seq,pending_complete_ack,last_error,attempts,next_retry_at,updated_at)
                SELECT sync_key,'hub','none',local_seq,0,0,NULL,0,NULL,? FROM sync_items
                ON CONFLICT(sync_key,target_id) DO UPDATE SET
                    confirmed_content='none', pushed_local_seq=excluded.pushed_local_seq,
                    remote_seq=0, last_error=NULL, attempts=0, next_retry_at=NULL, updated_at=excluded.updated_at;
                """, [.text(now)])
                let seqFloor = max(latestSeq, prunedThroughSeq)
                try upsertTargetCursorUnlocked(targetId: "hub", cursor: SyncWindowCursor(syncedSeq: seqFloor, windowHigh: seqFloor, catchupBefore: nil))
            }
        }
    }

    // MARK: - 配对持久化最小提交与密钥轮换幂等记录

    func savePairingCommit(_ commit: StoredPairingCommit) throws {
        try writeQueue.sync {
            try exec("""
            INSERT INTO macos_pairing_commits_v3(
                request_id,peer_device_id,peer_device_name,peer_platform,peer_tls_spki_sha256,
                transcript_hash,encrypted_bootstrap,confirm_true_sha256,confirm_false_sha256,
                applicant_proof_sha256,state,commit_expires_at,updated_at
            ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(request_id) DO UPDATE SET
                state=excluded.state, updated_at=excluded.updated_at;
            """, [
                .text(commit.requestId), .text(commit.peerDeviceId), .text(commit.peerDeviceName),
                .text(commit.peerPlatform), .text(commit.peerTLSSPKISHA256), .text(commit.transcriptHash),
                .blob(commit.encryptedBootstrap), .text(commit.confirmTrueSHA256), .text(commit.confirmFalseSHA256),
                .text(commit.applicantProofSHA256), .text(commit.state), .text(commit.commitExpiresAt),
                .text(Self.timestamp(Date()))
            ])
        }
    }

    private func loadPairingCommitUnlocked(requestId: String, on db: OpaquePointer?) -> StoredPairingCommit? {
        queryOne("""
        SELECT request_id,peer_device_id,peer_device_name,peer_platform,peer_tls_spki_sha256,
               transcript_hash,encrypted_bootstrap,confirm_true_sha256,confirm_false_sha256,
               applicant_proof_sha256,state,commit_expires_at
        FROM macos_pairing_commits_v3 WHERE request_id=?;
        """, [.text(requestId)], on: db) { r in
            StoredPairingCommit(
                requestId: r.text(0), peerDeviceId: r.text(1), peerDeviceName: r.text(2),
                peerPlatform: r.text(3), peerTLSSPKISHA256: r.text(4), transcriptHash: r.text(5),
                encryptedBootstrap: r.blob(6), confirmTrueSHA256: r.text(7), confirmFalseSHA256: r.text(8),
                applicantProofSHA256: r.text(9), state: r.text(10), commitExpiresAt: r.text(11)
            )
        }
    }

    func loadPairingCommit(requestId: String) -> StoredPairingCommit? {
        readQueue.sync { loadPairingCommitUnlocked(requestId: requestId, on: readDB) }
    }

    func finalizePairingCommit(requestId: String, accepted: Bool, currentEpoch: Int) throws {
        try writeQueue.sync {
            let now = Self.timestamp(Date())
            try transaction {
                guard let peer = loadPairingCommitUnlocked(requestId: requestId, on: writeDB) else { return }
                try exec(
                    "UPDATE macos_pairing_commits_v3 SET state=?, updated_at=? WHERE request_id=?;",
                    [.text(accepted ? "committed" : "aborted"), .text(now), .text(requestId)]
                )
                if accepted {
                    try upsertSyncPeerUnlocked(StoredSyncPeer(
                        deviceId: peer.peerDeviceId.lowercased(),
                        deviceName: peer.peerDeviceName,
                        platform: peer.peerPlatform,
                        tlsSPKISHA256: peer.peerTLSSPKISHA256,
                        authenticatedEpoch: currentEpoch,
                        lanHost: nil, lanPort: nil, lastSeenAt: Date(),
                        revokedAtMs: nil, restoredAtMs: nil
                    ))
                    try exec("""
                    UPDATE sync_removed_peers SET
                        restored_at_ms=MAX(COALESCE(restored_at_ms,0), MAX(removed_at_ms+1, ?)),
                        updated_at=?
                    WHERE device_id=?;
                    """, [.int64(Self.nowMs()), .text(now), .text(peer.peerDeviceId.lowercased())])
                }
            }
        }
    }

    func saveKeyRotationMarker(rotationId: String, spaceId: String, fromEpoch: Int, toEpoch: Int, bodySHA256: String) {
        writeQueue.sync {
            try? exec("""
            INSERT OR REPLACE INTO macos_key_rotations_v3(rotation_id,space_id,from_epoch,to_epoch,body_sha256,updated_at)
            VALUES(?,?,?,?,?,?);
            """, [
                .text(rotationId.lowercased()), .text(spaceId.lowercased()),
                .int(fromEpoch), .int(toEpoch),
                .text(bodySHA256.lowercased()), .text(Self.timestamp(Date()))
            ])
        }
    }

    func isExactKeyRotationReplay(rotationId: String, spaceId: String, fromEpoch: Int, toEpoch: Int, bodySHA256: String) -> Bool {
        readQueue.sync {
            queryOne("""
            SELECT 1 FROM macos_key_rotations_v3
            WHERE rotation_id=? AND space_id=? AND from_epoch=? AND to_epoch=? AND body_sha256=? LIMIT 1;
            """, [
                .text(rotationId.lowercased()), .text(spaceId.lowercased()),
                .int(fromEpoch), .int(toEpoch), .text(bodySHA256.lowercased())
            ], on: readDB) { _ in true } ?? false
        }
    }

    func savePendingRotationPlan(_ plan: PersistedPendingRotation) { saveJSONFile(plan, name: "pending-rotation-v3.json") }
    func loadPendingRotationPlan() -> PersistedPendingRotation? { loadJSONFile(PersistedPendingRotation.self, name: "pending-rotation-v3.json") }
    func clearPendingRotationPlan() { removeJSONFile(name: "pending-rotation-v3.json") }

    func savePendingPairConfirm(_ confirm: PersistedPendingPairConfirm) { saveJSONFile(confirm, name: "pending-pair-confirm-v3.json") }
    func loadPendingPairConfirm() -> PersistedPendingPairConfirm? { loadJSONFile(PersistedPendingPairConfirm.self, name: "pending-pair-confirm-v3.json") }
    func clearPendingPairConfirm() { removeJSONFile(name: "pending-pair-confirm-v3.json") }
}
