import Foundation
import SQLite3

// MARK: - 空间生命周期、统一空间索引重建、配对提交、密钥轮换幂等与云端重置

public struct PersistedPendingRotation: Codable, Sendable {
    public let rotationId: String
    public let spaceId: String
    public let fromEpoch: Int
    public let toEpoch: Int
    public let requestBodyBase64: String
    public var pendingPeerIds: [String]
}

public struct PersistedPendingPairConfirm: Codable, Sendable {
    public let requestId: String
    public let spaceId: String
    public let approverDeviceId: String
    public let approverHost: String?
    public let approverPort: Int
    public let approverPin: String
    public let confirmBodyBase64: String
    public let expiresAtMs: Int64
}

extension Database {
    public func loadOrCreateLocalSyncState(spaceName: String) throws -> ActiveSyncState {
        try writeQueue.sync {
            var state = try readSyncStateUnlocked()
            if state.spaceId.isEmpty || state.keyEpoch < 1 {
                let newSpaceId = SyncCrypto.uuidV7()
                let now = Self.timestamp(Date())
                try withThrowingStatement(
                    "UPDATE sync_state SET space_id=?,space_name=?,key_epoch=1,updated_at=? WHERE singleton_id=1;",
                    on: writeDB
                ) { st in
                    bindText(st, 1, newSpaceId); bindText(st, 2, spaceName); bindText(st, 3, now)
                    try requireDone(st)
                }
                state = try readSyncStateUnlocked()
            }
            return state
        }
    }

    public func activeSyncState() throws -> ActiveSyncState {
        try writeQueue.sync { try readSyncStateUnlocked() }
    }

    /// 更新当前同步空间的显示名称（上限 80 字符），并写入 `entity_kind = 'space'` 快照元数据触发全链端到端加密同步。
    public func updateSpaceName(_ spaceName: String, deviceId: String, keys: DerivedKeys) throws -> ActiveSyncState {
        try writeQueue.sync {
            try transaction {
                let clean = String(spaceName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
                let effective = clean.isEmpty ? "我的同步空间" : clean
                let now = Self.timestamp(Date())
                let state = try readSyncStateUnlocked()
                try withThrowingStatement(
                    "UPDATE sync_state SET space_name=?, updated_at=? WHERE singleton_id=1;",
                    on: writeDB
                ) { st in
                    bindText(st, 1, effective)
                    bindText(st, 2, now)
                    try requireDone(st)
                }
                let sid = state.spaceId.lowercased()
                if !sid.isEmpty {
                    let syncKey = SyncCrypto.spaceSyncKey(spaceId: sid)
                    let itemKey = SyncCrypto.itemKey(syncKey: syncKey, itemKeySecret: keys.itemKeySecret)
                    let lamport = try nextLamportUnlocked()
                    let localSeq = try nextLocalSeqUnlocked()
                    let devId = deviceId.lowercased()
                    try withThrowingStatement("""
                    INSERT INTO sync_items(
                        sync_key,entity_kind,item_id,item_key,origin,is_present,is_sensitive,is_protected,
                        content_ver_seq,content_ver_device,presence_ver_seq,presence_ver_device,
                        local_seq,hub_rev,payload_updated_at_ms,prep_state,prep_error,history_backfill,sync_eligible,updated_at
                    ) VALUES(?,'space',?,?,'local',1,0,1,?,?,?,?,?,0,?,'pending_state',NULL,0,1,?)
                    ON CONFLICT(sync_key) DO UPDATE SET
                        item_id=excluded.item_id,
                        item_key=excluded.item_key,
                        is_present=1,
                        is_sensitive=0,
                        is_protected=1,
                        content_ver_seq=excluded.content_ver_seq,
                        content_ver_device=excluded.content_ver_device,
                        presence_ver_seq=excluded.presence_ver_seq,
                        presence_ver_device=excluded.presence_ver_device,
                        local_seq=excluded.local_seq,
                        payload_updated_at_ms=excluded.payload_updated_at_ms,
                        prep_state='pending_state',
                        prep_error=NULL,
                        history_backfill=0,
                        sync_eligible=1,
                        updated_at=excluded.updated_at;
                    """, on: writeDB) { st in
                        bindText(st, 1, syncKey)
                        bindText(st, 2, sid)
                        bindText(st, 3, itemKey)
                        sqlite3_bind_int64(st, 4, lamport)
                        bindText(st, 5, devId)
                        sqlite3_bind_int64(st, 6, lamport)
                        bindText(st, 7, devId)
                        sqlite3_bind_int64(st, 8, localSeq)
                        sqlite3_bind_int64(st, 9, Self.nowMs())
                        bindText(st, 10, now)
                        try requireDone(st)
                    }
                }
            }
            return try readSyncStateUnlocked()
        }
    }

    public func hubCursor() -> (observed: Int64, applied: Int64, minimum: Int64) {
        readQueue.sync {
            let c = readTargetCursorReadUnlocked(targetId: "hub")
            return (max(c.syncedSeq, c.windowHigh), c.syncedSeq, 0)
        }
    }

    public func targetCursor(targetId: String) -> SyncWindowCursor {
        readQueue.sync { readTargetCursorReadUnlocked(targetId: targetId) }
    }

    public func saveTargetCursor(targetId: String, cursor: SyncWindowCursor) {
        writeQueue.sync {
            try? upsertTargetCursorUnlocked(targetId: targetId, cursor: cursor)
        }
    }

    /// 原子读-改-写游标，消除 WS 内联推进与 HTTP 同步响应之间的并发覆写倒退。
    @discardableResult
    public func updateTargetCursor<T>(targetId: String, _ mutate: (inout SyncWindowCursor) -> T) -> T {
        writeQueue.sync {
            var cursor = readTargetCursorUnlocked(targetId: targetId)
            let result = mutate(&cursor)
            try? upsertTargetCursorUnlocked(targetId: targetId, cursor: cursor)
            return result
        }
    }

    private func readTargetCursorUnlocked(targetId: String) -> SyncWindowCursor {
        var cur = SyncWindowCursor()
        withStatement("SELECT synced_seq,window_high,catchup_before FROM sync_target_cursors WHERE target_id=?;", on: writeDB) { st in
            bindText(st, 1, targetId)
            if sqlite3_step(st) == SQLITE_ROW {
                cur.syncedSeq = sqlite3_column_int64(st, 0)
                cur.windowHigh = sqlite3_column_int64(st, 1)
                cur.catchupBefore = colOptionalInt64(st, 2)
            }
        }
        return cur
    }

    public func listSyncPeers(includeRevoked: Bool = false) -> [StoredSyncPeer] {
        readQueue.sync {
            var out: [StoredSyncPeer] = []
            withStatement("""
            SELECT p.device_id,p.device_name,p.platform,p.tls_spki_sha256,p.authenticated_epoch,
                   p.lan_host,p.lan_port,p.last_seen_at,r.removed_at_ms,r.restored_at_ms
            FROM sync_peers p
            LEFT JOIN sync_removed_peers r ON r.device_id=p.device_id
            ORDER BY p.device_name, p.device_id;
            """, on: readDB) { st in
                while sqlite3_step(st) == SQLITE_ROW {
                    let peer = StoredSyncPeer(
                        deviceId: colText(st, 0), deviceName: colText(st, 1),
                        platform: colText(st, 2), tlsSPKISHA256: colText(st, 3),
                        authenticatedEpoch: Int(sqlite3_column_int64(st, 4)),
                        lanHost: colOptionalText(st, 5), lanPort: colOptionalInt(st, 6),
                        lastSeenAt: colOptionalText(st, 7).flatMap(Self.parseTimestamp),
                        revokedAtMs: colOptionalInt64(st, 8),
                        restoredAtMs: colOptionalInt64(st, 9)
                    )
                    if includeRevoked || !peer.isActivelyRevoked { out.append(peer) }
                }
            }
            return out
        }
    }

    public func upsertSyncPeer(_ peer: StoredSyncPeer) throws {
        try writeQueue.sync {
            try transaction {
                try upsertSyncPeerUnlocked(peer)
            }
        }
    }

    public func refreshPeerRoute(deviceId: String, host: String?, port: Int) throws {
        guard (1...65535).contains(port) else { return }
        try writeQueue.sync {
            let now = Self.timestamp(Date())
            try withThrowingStatement(
                "UPDATE sync_peers SET lan_host=COALESCE(?,lan_host), lan_port=?, last_seen_at=? WHERE device_id=?;",
                on: writeDB
            ) { st in
                bindOptionalText(st, 1, host)
                sqlite3_bind_int64(st, 2, Int64(port))
                bindText(st, 3, now); bindText(st, 4, deviceId.lowercased())
                try requireDone(st)
            }
        }
    }

    /// 收到对端最新设备名（mDNS / LAN 同步 / Hub 设备列表）时更新本地已配对设备显示名。
    @discardableResult
    public func updatePeerDeviceName(deviceId: String, deviceName: String) -> Bool {
        let trimmed = String(deviceName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        guard !trimmed.isEmpty else { return false }
        let lowerId = deviceId.lowercased()
        return writeQueue.sync {
            var changed = false
            withStatement("UPDATE sync_peers SET device_name=? WHERE device_id=? AND device_name<>?;", on: writeDB) { st in
                bindText(st, 1, trimmed)
                bindText(st, 2, lowerId)
                bindText(st, 3, trimmed)
                if sqlite3_step(st) == SQLITE_DONE {
                    changed = sqlite3_changes(writeDB) > 0
                }
            }
            return changed
        }
    }

    public func listRemovedPeers() -> [RemovedDeviceRecord] {
        readQueue.sync {
            var out: [RemovedDeviceRecord] = []
            withStatement("SELECT device_id,tls_spki_sha256,removed_at_ms,restored_at_ms FROM sync_removed_peers;", on: readDB) { st in
                while sqlite3_step(st) == SQLITE_ROW {
                    out.append(.init(
                        deviceId: colText(st, 0),
                        tlsSpkiSha256: colOptionalText(st, 1),
                        removedAtMs: sqlite3_column_int64(st, 2),
                        restoredAtMs: colOptionalInt64(st, 3)
                    ))
                }
            }
            return out
        }
    }

    public func isDeviceActivelyRevoked(_ deviceId: String) -> Bool {
        readQueue.sync {
            var revoked = false
            withStatement("SELECT removed_at_ms,restored_at_ms FROM sync_removed_peers WHERE device_id=?;", on: readDB) { st in
                bindText(st, 1, deviceId.lowercased())
                if sqlite3_step(st) == SQLITE_ROW {
                    let rem = sqlite3_column_int64(st, 0)
                    let rest = colOptionalInt64(st, 1)
                    revoked = rem > 0 && (rest == nil || rem > rest!)
                }
            }
            return revoked
        }
    }

    public func setPeerRevoked(deviceId: String, spki: String?, revoked: Bool) throws {
        try writeQueue.sync {
            try transaction {
                let nowMs = Self.nowMs()
                let now = Self.timestamp(Date())
                if revoked {
                    try withThrowingStatement("""
                    INSERT INTO sync_removed_peers(device_id,tls_spki_sha256,removed_at_ms,restored_at_ms,updated_at)
                    VALUES(?,?,?,NULL,?)
                    ON CONFLICT(device_id) DO UPDATE SET
                        removed_at_ms=MAX(removed_at_ms, MAX(COALESCE(restored_at_ms,0)+1, excluded.removed_at_ms)),
                        tls_spki_sha256=COALESCE(excluded.tls_spki_sha256, tls_spki_sha256),
                        updated_at=excluded.updated_at;
                    """, on: writeDB) { st in
                        bindText(st, 1, deviceId.lowercased()); bindOptionalText(st, 2, spki)
                        sqlite3_bind_int64(st, 3, nowMs); bindText(st, 4, now); try requireDone(st)
                    }
                } else {
                    try withThrowingStatement("""
                    UPDATE sync_removed_peers SET
                        restored_at_ms=MAX(COALESCE(restored_at_ms,0), MAX(removed_at_ms+1, ?)),
                        updated_at=?
                    WHERE device_id=?;
                    """, on: writeDB) { st in
                        sqlite3_bind_int64(st, 1, nowMs); bindText(st, 2, now); bindText(st, 3, deviceId.lowercased())
                        try requireDone(st)
                    }
                }
            }
        }
    }

    /// 合并远端 removed_devices CRDT；返回本机是否已被撤销。
    @discardableResult
    public func mergeRemovedDevices(_ incoming: [RemovedDeviceRecord], localDeviceId: String) throws -> Bool {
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
        try execute("""
        DELETE FROM sync_item_targets;
        DELETE FROM sync_target_cursors;
        DELETE FROM sync_item_payloads;
        DELETE FROM sync_items WHERE is_present=0;
        """, on: writeDB)
        if clearPeers {
            try execute("""
            DELETE FROM sync_items WHERE entity_kind='space';
            DELETE FROM sync_peers;
            DELETE FROM sync_removed_peers;
            """, on: writeDB)
        }

        // 重算所有 Blob 的新纪元 blob_id：先写入新 sync_blobs，再重建 sync_item_blobs，最后回收旧孤立 sync_blobs
        let existingBlobs: [StoredSyncBlob] = {
            var list: [StoredSyncBlob] = []
            withStatement("""
            SELECT b.sync_key,b.blob_id,b.role,b.optional,sb.plaintext_sha256,sb.chunk_hashes_json,
                   sb.plaintext_bytes,sb.ciphertext_bytes,sb.chunk_size,sb.chunk_count,b.is_zip,b.file_name,
                   b.local_path,sb.cloud_available,b.local_available
            FROM sync_item_blobs b
            JOIN sync_blobs sb ON sb.blob_id=b.blob_id;
            """, on: writeDB) { st in
                while sqlite3_step(st) == SQLITE_ROW { list.append(readSyncBlobRow(st)) }
            }
            return list
        }()
        try execute("DELETE FROM sync_item_blobs;", on: writeDB)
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
        var liveKeys: [String] = []
        try withThrowingStatement("""
        SELECT sync_key FROM sync_items
        WHERE prep_state <> 'pending_content'
          AND NOT (prep_state = 'failed' AND item_key IS NULL);
        """, on: writeDB) { st in
            while sqlite3_step(st) == SQLITE_ROW { liveKeys.append(colText(st, 0)) }
        }
        for sk in liveKeys {
            let ik = SyncCrypto.itemKey(syncKey: sk, itemKeySecret: newKeys.itemKeySecret)
            let localSeq = try nextLocalSeqUnlocked()
            try withThrowingStatement("""
            UPDATE sync_items SET item_key=?, hub_rev=0, local_seq=?, prep_state='pending_state', prep_error=NULL, updated_at=?
            WHERE sync_key=?;
            """, on: writeDB) { st in
                bindText(st, 1, ik); sqlite3_bind_int64(st, 2, localSeq); bindText(st, 3, now); bindText(st, 4, sk)
                try requireDone(st)
            }
        }
    }

    public func commitPairingBootstrap(
        bootstrap: PairBootstrapPayload,
        newKeys: DerivedKeys,
        approverHost: String?,
        approverPort: Int?
    ) throws -> ActiveSyncState {
        try writeQueue.sync {
            try transaction {
                let now = Self.timestamp(Date())
                try withThrowingStatement("""
                UPDATE sync_state SET
                    space_id=?, space_name=?, key_epoch=?, space_reset_generation=0, updated_at=?
                WHERE singleton_id=1;
                """, on: writeDB) { st in
                    bindText(st, 1, bootstrap.spaceId.lowercased()); bindText(st, 2, bootstrap.spaceName)
                    sqlite3_bind_int64(st, 3, Int64(bootstrap.keyEpoch)); bindText(st, 4, now); try requireDone(st)
                }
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

    public func resetToFreshLocalSpace(spaceId: String, spaceName: String, newKeys: DerivedKeys) throws -> ActiveSyncState {
        try writeQueue.sync {
            try transaction {
                let now = Self.timestamp(Date())
                try withThrowingStatement("""
                UPDATE sync_state SET
                    space_id=?, space_name=?, key_epoch=1, space_reset_generation=0, updated_at=?
                WHERE singleton_id=1;
                """, on: writeDB) { st in
                    bindText(st, 1, spaceId.lowercased()); bindText(st, 2, spaceName); bindText(st, 3, now); try requireDone(st)
                }
                try rebuildSpaceIndexUnlocked(newKeys: newKeys, clearPeers: true, now: now)
            }
            return try readSyncStateUnlocked()
        }
    }

    /// Epoch Cutover：单事务切换新 epoch、清空旧目标/游标/密文/旧墓碑并重算 item_key 与 blob_id（保留 space_reset_generation）。
    public func applyEpochCutover(toEpoch: Int, newKeys: DerivedKeys) throws {
        try writeQueue.sync {
            try transaction {
                let now = Self.timestamp(Date())
                try withThrowingStatement("UPDATE sync_state SET key_epoch=?, updated_at=? WHERE singleton_id=1;", on: writeDB) { st in
                    sqlite3_bind_int64(st, 1, Int64(toEpoch)); bindText(st, 2, now); try requireDone(st)
                }
                try rebuildSpaceIndexUnlocked(newKeys: newKeys, clearPeers: false, now: now)
                try withThrowingStatement("UPDATE sync_peers SET authenticated_epoch=?;", on: writeDB) { st in
                    sqlite3_bind_int64(st, 1, Int64(toEpoch)); try requireDone(st)
                }
            }
        }
    }

    /// 响应 Hub 云端空间重置：清零 cloud_available，并将既有条目 hub 目标标为 confirmed='none', pushed_local_seq=sync_items.local_seq，
    /// 推进 hub 游标至 max(latestSeq, prunedThroughSeq)。
    public func applyCloudSpaceReset(newGeneration: Int64, latestSeq: Int64, prunedThroughSeq: Int64) throws {
        try writeQueue.sync {
            try transaction {
                let now = Self.timestamp(Date())
                try withThrowingStatement(
                    "UPDATE sync_state SET space_reset_generation=MAX(space_reset_generation,?), updated_at=? WHERE singleton_id=1;",
                    on: writeDB
                ) { st in
                    sqlite3_bind_int64(st, 1, newGeneration); bindText(st, 2, now); try requireDone(st)
                }
                try withThrowingStatement("UPDATE sync_blobs SET cloud_available=0, updated_at=?;", on: writeDB) { st in
                    bindText(st, 1, now); try requireDone(st)
                }
                try execute("UPDATE sync_items SET hub_rev=0;", on: writeDB)
                try withThrowingStatement("""
                INSERT INTO sync_item_targets(sync_key,target_id,confirmed_content,pushed_local_seq,remote_seq,pending_complete_ack,last_error,attempts,next_retry_at,updated_at)
                SELECT sync_key,'hub','none',local_seq,0,0,NULL,0,NULL,? FROM sync_items
                ON CONFLICT(sync_key,target_id) DO UPDATE SET
                    confirmed_content='none', pushed_local_seq=excluded.pushed_local_seq,
                    remote_seq=0, last_error=NULL, attempts=0, next_retry_at=NULL, updated_at=excluded.updated_at;
                """, on: writeDB) { st in
                    bindText(st, 1, now); try requireDone(st)
                }
                let seqFloor = max(latestSeq, prunedThroughSeq)
                try upsertTargetCursorUnlocked(targetId: "hub", cursor: SyncWindowCursor(syncedSeq: seqFloor, windowHigh: seqFloor, catchupBefore: nil))
            }
        }
    }

    // MARK: - 配对持久化最小提交与密钥轮换幂等记录

    public func savePairingCommit(_ commit: StoredPairingCommit) throws {
        try writeQueue.sync {
            let now = Self.timestamp(Date())
            try withThrowingStatement("""
            INSERT INTO macos_pairing_commits_v3(
                request_id,peer_device_id,peer_device_name,peer_platform,peer_tls_spki_sha256,
                transcript_hash,encrypted_bootstrap,confirm_true_sha256,confirm_false_sha256,
                applicant_proof_sha256,state,commit_expires_at,updated_at
            ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(request_id) DO UPDATE SET
                state=excluded.state, updated_at=excluded.updated_at;
            """, on: writeDB) { st in
                bindText(st, 1, commit.requestId); bindText(st, 2, commit.peerDeviceId)
                bindText(st, 3, commit.peerDeviceName); bindText(st, 4, commit.peerPlatform)
                bindText(st, 5, commit.peerTLSSPKISHA256); bindText(st, 6, commit.transcriptHash)
                bindBlob(st, 7, commit.encryptedBootstrap); bindText(st, 8, commit.confirmTrueSHA256)
                bindText(st, 9, commit.confirmFalseSHA256); bindText(st, 10, commit.applicantProofSHA256)
                bindText(st, 11, commit.state); bindText(st, 12, commit.commitExpiresAt); bindText(st, 13, now)
                try requireDone(st)
            }
        }
    }

    public func loadPairingCommit(requestId: String) -> StoredPairingCommit? {
        readQueue.sync {
            var out: StoredPairingCommit?
            withStatement("""
            SELECT request_id,peer_device_id,peer_device_name,peer_platform,peer_tls_spki_sha256,
                   transcript_hash,encrypted_bootstrap,confirm_true_sha256,confirm_false_sha256,
                   applicant_proof_sha256,state,commit_expires_at
            FROM macos_pairing_commits_v3 WHERE request_id=?;
            """, on: readDB) { st in
                bindText(st, 1, requestId)
                if sqlite3_step(st) == SQLITE_ROW {
                    out = StoredPairingCommit(
                        requestId: colText(st, 0), peerDeviceId: colText(st, 1),
                        peerDeviceName: colText(st, 2), peerPlatform: colText(st, 3),
                        peerTLSSPKISHA256: colText(st, 4), transcriptHash: colText(st, 5),
                        encryptedBootstrap: colBlob(st, 6), confirmTrueSHA256: colText(st, 7),
                        confirmFalseSHA256: colText(st, 8), applicantProofSHA256: colText(st, 9),
                        state: colText(st, 10), commitExpiresAt: colText(st, 11)
                    )
                }
            }
            return out
        }
    }

    public func finalizePairingCommit(requestId: String, accepted: Bool, currentEpoch: Int) throws {
        try writeQueue.sync {
            let now = Self.timestamp(Date())
            try transaction {
                var peer: StoredPairingCommit?
                try withThrowingStatement("""
                SELECT request_id,peer_device_id,peer_device_name,peer_platform,peer_tls_spki_sha256,
                       transcript_hash,encrypted_bootstrap,confirm_true_sha256,confirm_false_sha256,
                       applicant_proof_sha256,state,commit_expires_at
                FROM macos_pairing_commits_v3 WHERE request_id=?;
                """, on: writeDB) { st in
                    bindText(st, 1, requestId)
                    if sqlite3_step(st) == SQLITE_ROW {
                        peer = StoredPairingCommit(
                            requestId: colText(st, 0), peerDeviceId: colText(st, 1),
                            peerDeviceName: colText(st, 2), peerPlatform: colText(st, 3),
                            peerTLSSPKISHA256: colText(st, 4), transcriptHash: colText(st, 5),
                            encryptedBootstrap: colBlob(st, 6), confirmTrueSHA256: colText(st, 7),
                            confirmFalseSHA256: colText(st, 8), applicantProofSHA256: colText(st, 9),
                            state: colText(st, 10), commitExpiresAt: colText(st, 11)
                        )
                    }
                }
                guard let peer else { return }
                let nextState = accepted ? "committed" : "aborted"
                try withThrowingStatement("UPDATE macos_pairing_commits_v3 SET state=?, updated_at=? WHERE request_id=?;", on: writeDB) { st in
                    bindText(st, 1, nextState); bindText(st, 2, now); bindText(st, 3, requestId); try requireDone(st)
                }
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
                    try withThrowingStatement("""
                    UPDATE sync_removed_peers SET
                        restored_at_ms=MAX(COALESCE(restored_at_ms,0), MAX(removed_at_ms+1, ?)),
                        updated_at=?
                    WHERE device_id=?;
                    """, on: writeDB) { st in
                        sqlite3_bind_int64(st, 1, Self.nowMs()); bindText(st, 2, now); bindText(st, 3, peer.peerDeviceId.lowercased())
                        try requireDone(st)
                    }
                }
            }
        }
    }

    public func saveKeyRotationMarker(rotationId: String, spaceId: String, fromEpoch: Int, toEpoch: Int, bodySHA256: String) {
        writeQueue.sync {
            let now = Self.timestamp(Date())
            withStatement("""
            INSERT OR REPLACE INTO macos_key_rotations_v3(rotation_id,space_id,from_epoch,to_epoch,body_sha256,updated_at)
            VALUES(?,?,?,?,?,?);
            """, on: writeDB) { st in
                bindText(st, 1, rotationId.lowercased())
                bindText(st, 2, spaceId.lowercased())
                sqlite3_bind_int64(st, 3, Int64(fromEpoch))
                sqlite3_bind_int64(st, 4, Int64(toEpoch))
                bindText(st, 5, bodySHA256.lowercased())
                bindText(st, 6, now)
                sqlite3_step(st)
            }
        }
    }

    public func isExactKeyRotationReplay(rotationId: String, spaceId: String, fromEpoch: Int, toEpoch: Int, bodySHA256: String) -> Bool {
        readQueue.sync {
            var matched = false
            withStatement("""
            SELECT 1 FROM macos_key_rotations_v3
            WHERE rotation_id=? AND space_id=? AND from_epoch=? AND to_epoch=? AND body_sha256=? LIMIT 1;
            """, on: readDB) { st in
                bindText(st, 1, rotationId.lowercased())
                bindText(st, 2, spaceId.lowercased())
                sqlite3_bind_int64(st, 3, Int64(fromEpoch))
                sqlite3_bind_int64(st, 4, Int64(toEpoch))
                bindText(st, 5, bodySHA256.lowercased())
                matched = sqlite3_step(st) == SQLITE_ROW
            }
            return matched
        }
    }

    public func savePendingRotationPlan(_ plan: PersistedPendingRotation) {
        let url = dataDir.appendingPathComponent("pending-rotation-v3.json")
        if let data = try? JSONEncoder().encode(plan) {
            try? data.write(to: url, options: .atomic)
        }
    }

    public func loadPendingRotationPlan() -> PersistedPendingRotation? {
        let url = dataDir.appendingPathComponent("pending-rotation-v3.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(PersistedPendingRotation.self, from: data)
    }

    public func clearPendingRotationPlan() {
        let url = dataDir.appendingPathComponent("pending-rotation-v3.json")
        try? FileManager.default.removeItem(at: url)
    }

    public func savePendingPairConfirm(_ confirm: PersistedPendingPairConfirm) {
        let url = dataDir.appendingPathComponent("pending-pair-confirm-v3.json")
        if let data = try? JSONEncoder().encode(confirm) {
            try? data.write(to: url, options: .atomic)
        }
    }

    public func loadPendingPairConfirm() -> PersistedPendingPairConfirm? {
        let url = dataDir.appendingPathComponent("pending-pair-confirm-v3.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(PersistedPendingPairConfirm.self, from: data)
    }

    public func clearPendingPairConfirm() {
        let url = dataDir.appendingPathComponent("pending-pair-confirm-v3.json")
        try? FileManager.default.removeItem(at: url)
    }
}
