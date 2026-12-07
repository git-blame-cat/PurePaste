import Foundation
import SQLite3

// MARK: - 密文快照准备、零合成待推谓词与 7 字段 CRDT 入站合并

extension Database {
    /// 扫描 prep_state='pending_state' 的条目，生成并加密 v3 快照写入 sync_item_payloads（含 sealed_deleted / sealed_protected）。
    public func preparePendingSnapshots(keys: DerivedKeys, limit: Int = 64) throws -> Int {
        try writeQueue.sync {
            var count = 0
            try transaction {
                var candidates: [(syncKey: String, entityKind: String, itemId: String?, isPresent: Bool, isSensitive: Bool, syncEligible: Bool, isProtected: Bool, versions: CRDTItemVersions)] = []
                try withThrowingStatement("""
                SELECT sync_key,entity_kind,item_id,is_present,is_sensitive,sync_eligible,is_protected,
                       content_ver_seq,content_ver_device,presence_ver_seq,presence_ver_device,
                       favorite_ver_seq,favorite_ver_device,pinned_ver_seq,pinned_ver_device,
                       note_ver_seq,note_ver_device,group_ref_ver_seq,group_ref_ver_device,
                       sensitive_ver_seq,sensitive_ver_device
                FROM sync_items
                WHERE prep_state='pending_state'
                ORDER BY history_backfill ASC, local_seq ASC
                LIMIT ?;
                """, on: writeDB) { st in
                    sqlite3_bind_int64(st, 1, Int64(limit))
                    while sqlite3_step(st) == SQLITE_ROW {
                        let vers = CRDTItemVersions(
                            content: .init(seq: sqlite3_column_int64(st, 7), deviceId: colText(st, 8)),
                            presence: .init(seq: sqlite3_column_int64(st, 9), deviceId: colText(st, 10)),
                            favorite: .init(seq: sqlite3_column_int64(st, 11), deviceId: colText(st, 12)),
                            pinned: .init(seq: sqlite3_column_int64(st, 13), deviceId: colText(st, 14)),
                            note: .init(seq: sqlite3_column_int64(st, 15), deviceId: colText(st, 16)),
                            groupRef: .init(seq: sqlite3_column_int64(st, 17), deviceId: colText(st, 18)),
                            sensitive: .init(seq: sqlite3_column_int64(st, 19), deviceId: colText(st, 20))
                        )
                        candidates.append((
                            colText(st, 0), colText(st, 1), colOptionalText(st, 2),
                            sqlite3_column_int(st, 3) != 0, sqlite3_column_int(st, 4) != 0,
                            sqlite3_column_int(st, 5) != 0, sqlite3_column_int(st, 6) != 0, vers
                        ))
                    }
                }

                let now = Self.timestamp(Date())
                for c in candidates {
                    let itemKey = SyncCrypto.itemKey(syncKey: c.syncKey, itemKeySecret: keys.itemKeySecret)
                    let plaintext: Data
                    // 若已同步过的条目被标记为敏感且关闭敏感同步（sync_eligible=0 且曾推送过），对远端密封一条墓碑
                    let sealAsRemoteTombstone = c.entityKind == "item" && c.isPresent && c.isSensitive && !c.syncEligible && hasEverSyncedUnlocked(syncKey: c.syncKey)
                    let deleted = c.entityKind == "space" ? false : (!c.isPresent || sealAsRemoteTombstone)
                    let protected = (c.entityKind == "group" || c.entityKind == "space") ? true : (!deleted && c.isProtected)

                    if c.entityKind == "space" {
                        let state = try readSyncStateUnlocked()
                        let sid = state.spaceId.lowercased()
                        guard !sid.isEmpty, c.syncKey == SyncCrypto.spaceSyncKey(spaceId: sid) else {
                            try markPrepErrorUnlocked(syncKey: c.syncKey, error: "space_sync_key_mismatch", now: now)
                            continue
                        }
                        let cleanName = String(state.spaceName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
                        let effectiveName = cleanName.isEmpty ? "我的同步空间" : cleanName
                        let snap = SpaceSnapshotPayload(
                            syncKey: c.syncKey,
                            isPresent: true,
                            versions: CRDTGroupVersions(content: c.versions.content, presence: c.versions.presence),
                            space: SnapshotSpaceBody(spaceId: sid, name: effectiveName, updatedAt: now),
                            blobs: []
                        )
                        plaintext = try JSONEncoder.protocolV3.encode(snap)
                    } else if c.entityKind == "group" {
                        let groupBody: SnapshotGroupBody? = c.isPresent ? loadGroupBodyUnlocked(groupId: c.syncKey) : nil
                        let snap = GroupSnapshotPayload(
                            syncKey: c.syncKey,
                            isPresent: c.isPresent && groupBody != nil,
                            versions: CRDTGroupVersions(content: c.versions.content, presence: c.versions.presence),
                            group: groupBody
                        )
                        plaintext = try JSONEncoder.protocolV3.encode(snap)
                    } else if !deleted {
                        guard let body = loadSnapshotItemBodyUnlocked(syncKey: c.syncKey) else {
                            try markPrepErrorUnlocked(syncKey: c.syncKey, error: "local_item_missing", now: now)
                            continue
                        }
                        if body.content.utf8.count > ProtocolV3.maxTextFieldBytes
                            || (body.richContent?.utf8.count ?? 0) > ProtocolV3.maxTextFieldBytes
                            || (body.note?.utf8.count ?? 0) > ProtocolV3.maxTextFieldBytes {
                            try markPrepErrorUnlocked(syncKey: c.syncKey, error: "text_field_too_large", now: now)
                            continue
                        }
                        let blobs = loadBlobsForSyncKeyUnlocked(syncKey: c.syncKey)
                            .sorted { $0.blobId < $1.blobId }
                            .map {
                                SnapshotBlobDescriptor(
                                    blobId: $0.blobId, role: $0.role, optional: $0.optional,
                                    plaintextSHA256: $0.plaintextSHA256, plaintextBytes: $0.plaintextBytes,
                                    ciphertextBytes: $0.ciphertextBytes, chunkSize: $0.chunkSize,
                                    chunkCount: $0.chunkCount, isZip: $0.isZip, fileName: $0.fileName
                                )
                            }
                        let snap = ItemSnapshotPayload(
                            syncKey: c.syncKey, isPresent: true, versions: c.versions,
                            item: body, blobs: blobs
                        )
                        plaintext = try JSONEncoder.protocolV3.encode(snap)
                    } else {
                        let snap = ItemSnapshotPayload(
                            syncKey: c.syncKey, isPresent: false, versions: c.versions,
                            item: nil, blobs: []
                        )
                        plaintext = try JSONEncoder.protocolV3.encode(snap)
                    }

                    if plaintext.count > ProtocolV3.snapshotPlaintextLimit {
                        try markPrepErrorUnlocked(syncKey: c.syncKey, error: "payload_too_large", now: now)
                        continue
                    }

                    let envelope = try SyncCrypto.sealEnvelopeAutoCompress(
                        plaintext: plaintext,
                        encKey: keys.encKey,
                        allowCompress: true,
                        aadBuilder: { flags in
                            SyncCrypto.itemSnapshotAAD(
                                spaceId: keys.spaceId, keyEpoch: keys.keyEpoch,
                                itemKey: itemKey, entityKind: c.entityKind,
                                deleted: deleted, protected: protected, flags: flags
                            )
                        }
                    )
                    let envSHA = SyncCrypto.sha256Hex(envelope)

                    try withThrowingStatement("""
                    INSERT INTO sync_item_payloads(sync_key,key_epoch,sealed_deleted,sealed_protected,envelope,envelope_sha256,updated_at)
                    VALUES(?,?,?,?,?,?,?)
                    ON CONFLICT(sync_key) DO UPDATE SET
                        key_epoch=excluded.key_epoch, sealed_deleted=excluded.sealed_deleted,
                        sealed_protected=excluded.sealed_protected, envelope=excluded.envelope,
                        envelope_sha256=excluded.envelope_sha256, updated_at=excluded.updated_at;
                    """, on: writeDB) { st in
                        bindText(st, 1, c.syncKey); sqlite3_bind_int64(st, 2, Int64(keys.keyEpoch))
                        sqlite3_bind_int(st, 3, deleted ? 1 : 0); sqlite3_bind_int(st, 4, protected ? 1 : 0)
                        bindBlob(st, 5, envelope); bindText(st, 6, envSHA); bindText(st, 7, now)
                        try requireDone(st)
                    }
                    try withThrowingStatement(
                        "UPDATE sync_items SET item_key=?, prep_state='ready', prep_error=NULL, updated_at=? WHERE sync_key=?;",
                        on: writeDB
                    ) { st in
                        bindText(st, 1, itemKey); bindText(st, 2, now); bindText(st, 3, c.syncKey)
                        try requireDone(st)
                    }
                    count += 1
                }
            }
            return count
        }
    }

    private func hasEverSyncedUnlocked(syncKey: String) -> Bool {
        var found = false
        withStatement("""
        SELECT 1 FROM sync_items WHERE sync_key=? AND (hub_rev > 0 OR EXISTS (SELECT 1 FROM sync_item_targets t WHERE t.sync_key=? AND t.pushed_local_seq > 0)) LIMIT 1;
        """, on: writeDB) { st in
            bindText(st, 1, syncKey); bindText(st, 2, syncKey)
            found = sqlite3_step(st) == SQLITE_ROW
        }
        return found
    }

    /// 零合成待发数学谓词查询：实时派生某目标待推送条目，含不可变 sync_eligible 与敏感过滤开关。
    public func pendingPushCandidates(targetId: String, syncSensitive: Bool, limit: Int = 50) -> [PendingPushCandidate] {
        readQueue.sync {
            let now = Self.timestamp(Date())
            var out: [PendingPushCandidate] = []
            withStatement("""
            SELECT si.sync_key, si.item_key, si.entity_kind, p.key_epoch, si.hub_rev, si.local_seq,
                   p.sealed_deleted, p.sealed_protected, p.envelope, p.envelope_sha256
            FROM sync_items si
            JOIN sync_item_payloads p ON p.sync_key=si.sync_key
            LEFT JOIN sync_item_targets t ON t.sync_key=si.sync_key AND t.target_id=?
            WHERE si.prep_state='ready'
              AND si.item_key IS NOT NULL
              AND (si.sync_eligible=1 OR p.sealed_deleted=1)
              AND (si.is_sensitive=0 OR ?=1 OR p.sealed_deleted=1)
              AND si.local_seq > COALESCE(t.pushed_local_seq, 0)
              AND (t.next_retry_at IS NULL OR t.next_retry_at <= ?)
            ORDER BY si.history_backfill ASC, si.local_seq ASC
            LIMIT ?;
            """, on: readDB) { st in
                bindText(st, 1, targetId)
                sqlite3_bind_int(st, 2, syncSensitive ? 1 : 0)
                bindText(st, 3, now)
                sqlite3_bind_int64(st, 4, Int64(max(1, min(limit, ProtocolV3.syncBatchCount))))
                while sqlite3_step(st) == SQLITE_ROW {
                    let syncKey = colText(st, 0)
                    let deleted = sqlite3_column_int(st, 6) != 0
                    let blobs = deleted ? [] : loadBlobsReadUnlocked(syncKey: syncKey)
                    let blobIds = blobs.map(\.blobId).sorted()
                    let reqIds = blobs.filter { !$0.optional }.map(\.blobId).sorted()
                    let availIds = blobs.filter(\.localAvailable).map(\.blobId).sorted()
                    let inlineCandidates = blobs.filter {
                        $0.localAvailable && $0.plaintextBytes <= Int64(ProtocolV3.inlineBlobLimit) && $0.chunkCount == 1
                    }
                    out.append(PendingPushCandidate(
                        syncKey: syncKey, itemKey: colText(st, 1), entityKind: colText(st, 2),
                        keyEpoch: Int(sqlite3_column_int64(st, 3)), hubRev: sqlite3_column_int64(st, 4),
                        localSeq: sqlite3_column_int64(st, 5), deleted: deleted,
                        protected: sqlite3_column_int(st, 7) != 0,
                        envelope: colBlob(st, 8), envelopeSHA256: colText(st, 9),
                        blobIds: blobIds, requiredBlobIds: reqIds, availableBlobIds: availIds,
                        inlineCandidates: inlineCandidates
                    ))
                }
            }
            return out
        }
    }

    /// 供 LAN 响应拉取：返回 local_seq > afterSeq 且 <= preWriteLatestSeq（倒序）的就绪快照，严格遵循 sync_eligible。
    public func localPullItems(afterSeq: Int64, beforeSeq: Int64?, maxSeq: Int64, syncSensitive: Bool, limit: Int) -> ([WireSyncItem], Int64?, Bool, [StoredSyncBlob]) {
        readQueue.sync {
            let cappedLimit = max(1, min(limit, 50))
            var rows: [(WireSyncItem, [StoredSyncBlob])] = []
            var upper = maxSeq
            if let beforeSeq, beforeSeq > 0 { upper = min(upper, beforeSeq - 1) }
            guard upper > afterSeq else { return ([], nil, false, []) }
            withStatement("""
            SELECT si.local_seq, si.sync_key, si.item_key, si.entity_kind, p.key_epoch, si.hub_rev,
                   p.sealed_deleted, p.sealed_protected, p.envelope, p.envelope_sha256, si.updated_at
            FROM sync_items si
            JOIN sync_item_payloads p ON p.sync_key=si.sync_key
            WHERE si.prep_state='ready' AND si.item_key IS NOT NULL
              AND (si.sync_eligible=1 OR p.sealed_deleted=1)
              AND (si.is_sensitive=0 OR ?=1 OR p.sealed_deleted=1)
              AND si.local_seq > ? AND si.local_seq <= ?
            ORDER BY si.local_seq DESC
            LIMIT ?;
            """, on: readDB) { st in
                sqlite3_bind_int(st, 1, syncSensitive ? 1 : 0)
                sqlite3_bind_int64(st, 2, afterSeq)
                sqlite3_bind_int64(st, 3, upper)
                sqlite3_bind_int64(st, 4, Int64(cappedLimit + 1))
                while sqlite3_step(st) == SQLITE_ROW {
                    let syncKey = colText(st, 1)
                    let deleted = sqlite3_column_int(st, 6) != 0
                    let blobs = deleted ? [] : loadBlobsReadUnlocked(syncKey: syncKey)
                    let avail = blobs.filter(\.localAvailable).map(\.blobId).sorted()
                    let itemInline = blobs.filter {
                        $0.localAvailable && $0.plaintextBytes <= Int64(ProtocolV3.inlineBlobLimit) && $0.chunkCount == 1
                    }
                    let wire = WireSyncItem(
                        seq: sqlite3_column_int64(st, 0),
                        itemKey: colText(st, 2), entityKind: colText(st, 3),
                        keyEpoch: Int(sqlite3_column_int64(st, 4)), hubRev: sqlite3_column_int64(st, 5),
                        deleted: deleted, protected: sqlite3_column_int(st, 7) != 0,
                        blobIds: blobs.map(\.blobId).sorted(),
                        requiredBlobIds: blobs.filter { !$0.optional }.map(\.blobId).sorted(),
                        availableBlobIds: avail,
                        envelope: SyncCrypto.base64UrlEncode(colBlob(st, 8)),
                        envelopeSHA256: colText(st, 9), updatedAt: colText(st, 10)
                    )
                    rows.append((wire, itemInline))
                }
            }
            var hasMore = false
            if rows.count > cappedLimit {
                hasMore = true
                rows = Array(rows.prefix(cappedLimit))
            }
            let items = rows.map(\.0)
            let inlineBlobs = rows.flatMap(\.1)
            return (items, items.last?.seq, hasMore, inlineBlobs)
        }
    }

    public func recordHubSyncAccepted(_ accepted: [SyncAcceptedItem], pushedSeqByItemKey: [String: Int64], requiredBlobCountByItemKey: [String: Int]) throws {
        try writeQueue.sync {
            try transaction {
                let now = Self.timestamp(Date())
                for acc in accepted {
                    guard let syncKey = findSyncKeyByItemKeyUnlocked(acc.itemKey) else { continue }
                    let pushedSeq = pushedSeqByItemKey[acc.itemKey] ?? 0
                    let reqCount = requiredBlobCountByItemKey[acc.itemKey] ?? 0
                    let availSet = Set(acc.availableBlobIds)
                    // Hub 返回的 available_blob_ids 是云端权威真相，双向覆写 sync_blobs.cloud_available
                    let blobs = loadBlobsForSyncKeyUnlocked(syncKey: syncKey)
                    for b in blobs {
                        try setBlobCloudAvailableUnlocked(blobId: b.blobId, available: availSet.contains(b.blobId), now: now)
                    }
                    let allReqOnCloud = reqCount == 0 || blobs.filter { !$0.optional }.allSatisfy { availSet.contains($0.blobId) }
                    let confirmed = allReqOnCloud ? "complete" : "metadata"
                    // Hub 权威 hub_rev 直接覆写（不做 MAX），避免清空云端或淘汰重建后被旧高 rev 锁死
                    try withThrowingStatement("UPDATE sync_items SET hub_rev=?, updated_at=? WHERE sync_key=?;", on: writeDB) { st in
                        sqlite3_bind_int64(st, 1, acc.hubRev); bindText(st, 2, now); bindText(st, 3, syncKey); try requireDone(st)
                    }
                    try upsertTargetFactUnlocked(
                        syncKey: syncKey, targetId: "hub",
                        confirmedContent: confirmed, pushedLocalSeq: pushedSeq,
                        remoteSeq: acc.seq, pendingCompleteAck: false, lastError: nil, now: now
                    )
                }
            }
        }
    }

    public func recordHubSyncRejected(_ rejected: [SyncRejectedItem]) {
        writeQueue.sync {
            let now = Self.timestamp(Date())
            let permanentCodes: Set<String> = [
                "payload_too_large", "invalid_envelope", "invalid_item_key",
                "invalid_entity_kind", "invalid_hub_rev", "invalid_group_protection",
                "invalid_blob_list", "invalid_blob_id", "invalid_envelope_sha256",
                "invalid_envelope_header", "envelope_sha256_mismatch"
            ]
            try? transaction {
                for r in rejected {
                    guard let syncKey = findSyncKeyByItemKeyUnlocked(r.itemKey) else { continue }
                    if permanentCodes.contains(r.code) {
                        try markPrepErrorUnlocked(syncKey: syncKey, error: r.code, now: now)
                    } else {
                        try upsertTargetErrorUnlocked(syncKey: syncKey, targetId: "hub", error: "\(r.code): \(r.message)", now: now)
                    }
                }
            }
        }
    }

    @discardableResult
    public func recordTargetAcks(targetId: String, acks: [LANAckEntry], pushedSeqByItemKey: [String: Int64] = [:]) throws -> [String] {
        try writeQueue.sync {
            var completedSyncKeys: [String] = []
            try transaction {
                let now = Self.timestamp(Date())
                for ack in acks {
                    guard let syncKey = findSyncKeyByItemKeyUnlocked(ack.itemKey) else { continue }
                    if ack.confirmedContent == "complete" {
                        completedSyncKeys.append(syncKey)
                    }
                    var pushedSeq = pushedSeqByItemKey[ack.itemKey] ?? 0
                    // 独立 /lan/v3/acks 或经 Hub 先达再走 LAN 下载的条目可能未携带 pushedSeq，收到 complete 时按当前 local_seq 补齐避免卡在 queued
                    if pushedSeq == 0 && ack.confirmedContent == "complete" {
                        withStatement("SELECT local_seq FROM sync_items WHERE sync_key=?;", on: writeDB) { st in
                            bindText(st, 1, syncKey)
                            if sqlite3_step(st) == SQLITE_ROW {
                                pushedSeq = sqlite3_column_int64(st, 0)
                            }
                        }
                    }
                    try upsertTargetFactUnlocked(
                        syncKey: syncKey, targetId: targetId,
                        confirmedContent: ack.confirmedContent,
                        pushedLocalSeq: pushedSeq, remoteSeq: 0,
                        pendingCompleteAck: false, lastError: nil, now: now
                    )
                }
            }
            return completedSyncKeys
        }
    }

    public func pendingCompleteAcks(targetId: String) -> [LANAckEntry] {
        readQueue.sync {
            var out: [LANAckEntry] = []
            withStatement("""
            SELECT si.item_key FROM sync_item_targets t
            JOIN sync_items si ON si.sync_key=t.sync_key
            WHERE t.target_id=? AND t.pending_complete_ack=1 AND si.item_key IS NOT NULL;
            """, on: readDB) { st in
                bindText(st, 1, targetId)
                while sqlite3_step(st) == SQLITE_ROW {
                    out.append(.init(itemKey: colText(st, 0), confirmedContent: "complete"))
                }
            }
            return out
        }
    }

    public func clearPendingCompleteAcks(targetId: String, itemKeys: [String]) {
        writeQueue.sync {
            try? transaction {
                for ik in itemKeys {
                    if let sk = findSyncKeyByItemKeyUnlocked(ik) {
                        try withThrowingStatement(
                            "UPDATE sync_item_targets SET pending_complete_ack=0 WHERE sync_key=? AND target_id=?;",
                            on: writeDB
                        ) { st in
                            bindText(st, 1, sk); bindText(st, 2, targetId); try requireDone(st)
                        }
                    }
                }
            }
        }
    }

    /// 入站加密快照批量合并（同时服务 Hub pull / Hub conflict / Hub WS / LAN sync）。
    public func applyInboundWireItems(
        _ wireItems: [WireSyncItem],
        sourceTargetId: String,
        keys: DerivedKeys,
        inlineBlobPayloads: [String: Data] = [:],
        autoDownloadMaxBytes: Int64 = 100 * 1_024 * 1_024
    ) throws -> InboundSyncApplyOutcome {
        try writeQueue.sync {
            var committedItems: [ClipboardItem] = []
            var acks: [LANAckEntry] = []
            var changedAny = false
            var needRepushAny = false
            var decryptionFailedAny = false
            var updatedSpaceName: String? = nil

            try transaction {
                let now = Self.timestamp(Date())
                let isHub = sourceTargetId == "hub"

                for wire in wireItems {
                    guard wire.keyEpoch == keys.keyEpoch,
                          let envData = SyncCrypto.strictBase64UrlDecode(wire.envelope),
                          SyncCrypto.sha256Hex(envData) == wire.envelopeSHA256 else {
                        decryptionFailedAny = true
                        continue
                    }

                    let decrypted: Data
                    do {
                        decrypted = try SyncCrypto.openEnvelope(
                            envelope: envData,
                            encKey: keys.encKey,
                            maximumPlaintextBytes: ProtocolV3.snapshotPlaintextLimit,
                            aadBuilder: { flags in
                                SyncCrypto.itemSnapshotAAD(
                                    spaceId: keys.spaceId, keyEpoch: wire.keyEpoch,
                                    itemKey: wire.itemKey, entityKind: wire.entityKind,
                                    deleted: wire.deleted, protected: wire.protected, flags: flags
                                )
                            }
                        ).0
                    } catch {
                        decryptionFailedAny = true
                        continue
                    }

                    if wire.entityKind == "space" {
                        guard !wire.deleted, wire.protected,
                              let remote = try? JSONDecoder.protocolV3.decode(SpaceSnapshotPayload.self, from: decrypted),
                              remote.isPresent,
                              remote.space.spaceId.lowercased() == keys.spaceId.lowercased(),
                              remote.syncKey.lowercased() == SyncCrypto.spaceSyncKey(spaceId: keys.spaceId) else {
                            decryptionFailedAny = true
                            continue
                        }
                        let cleanName = remote.space.name.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !cleanName.isEmpty, cleanName.count <= 80 else {
                            decryptionFailedAny = true
                            continue
                        }
                        try observeLamportUnlocked(remote.versions.maxSeq)
                        let (appliedName, changed, repush) = try applyInboundSpaceUnlocked(
                            remote: remote, cleanName: cleanName, wire: wire, sourceTargetId: sourceTargetId, now: now
                        )
                        if let appliedName { updatedSpaceName = appliedName }
                        if changed { changedAny = true }
                        if repush { needRepushAny = true }
                        acks.append(.init(itemKey: wire.itemKey, confirmedContent: "complete"))
                        continue
                    }

                    if wire.entityKind == "group" {
                        guard let remote = try? JSONDecoder.protocolV3.decode(GroupSnapshotPayload.self, from: decrypted) else {
                            decryptionFailedAny = true
                            continue
                        }
                        try observeLamportUnlocked(remote.versions.maxSeq)
                        let (changed, repush) = try applyInboundGroupUnlocked(remote: remote, wire: wire, sourceTargetId: sourceTargetId, now: now)
                        if changed { changedAny = true }
                        if repush { needRepushAny = true }
                        acks.append(.init(itemKey: wire.itemKey, confirmedContent: "complete"))
                        continue
                    }

                    guard let remote = try? JSONDecoder.protocolV3.decode(ItemSnapshotPayload.self, from: decrypted) else {
                        decryptionFailedAny = true
                        continue
                    }
                    try observeLamportUnlocked(remote.versions.maxSeq)

                    let (liveItem, confirmed, changed, repush) = try applyInboundItemUnlocked(
                        remote: remote, wire: wire, sourceTargetId: sourceTargetId,
                        isHub: isHub, keys: keys, inlineBlobPayloads: inlineBlobPayloads,
                        autoDownloadMaxBytes: autoDownloadMaxBytes, now: now
                    )
                    if changed { changedAny = true }
                    if repush { needRepushAny = true }
                    if let liveItem { committedItems.append(liveItem) }
                    acks.append(.init(itemKey: wire.itemKey, confirmedContent: confirmed))
                }
            }
            if changedAny { cleanupOrphanedManagedFilesUnlocked() }
            return InboundSyncApplyOutcome(
                committedItems: committedItems, acks: acks,
                changedAny: changedAny, needRepushAny: needRepushAny,
                decryptionFailedAny: decryptionFailedAny,
                updatedSpaceName: updatedSpaceName
            )
        }
    }

    private func applyInboundSpaceUnlocked(
        remote: SpaceSnapshotPayload,
        cleanName: String,
        wire: WireSyncItem,
        sourceTargetId: String,
        now: String
    ) throws -> (appliedName: String?, changed: Bool, needRepush: Bool) {
        let localVer = loadSpaceVersionsUnlocked(syncKey: remote.syncKey)
        let localContentVer = localVer?.versions.content ?? .init()
        let localPresenceVer = localVer?.versions.presence ?? .init()
        let currentState = try readSyncStateUnlocked()

        let remoteWins: Bool
        if localVer == nil {
            remoteWins = true
        } else if remote.versions.content > localContentVer {
            remoteWins = true
        } else if localContentVer > remote.versions.content {
            remoteWins = false
        } else {
            // 精确平局按 UTF-8 字典序可交换收敛
            remoteWins = currentState.spaceName.utf8.lexicographicallyPrecedes(cleanName.utf8) || currentState.spaceName == cleanName
        }

        let mergedContentVer = max(localContentVer, remote.versions.content)
        let mergedPresenceVer = max(localPresenceVer, remote.versions.presence)
        let needRepush = (localVer != nil) && (
            !remoteWins
            || mergedContentVer > remote.versions.content
            || mergedPresenceVer > remote.versions.presence
        )
        let localChanged = (localVer == nil)
            || (remoteWins && currentState.spaceName != cleanName)
            || mergedContentVer > localContentVer
            || mergedPresenceVer > localPresenceVer
        let canReuseSealedLocal = !localChanged && hasReadyLocalPayloadUnlocked(syncKey: remote.syncKey, keyEpoch: wire.keyEpoch)
        let needsReseal = needRepush && !canReuseSealedLocal
        let localSeq = needsReseal ? (try nextLocalSeqUnlocked()) : (localVer?.localSeq ?? 0)
        let spaceIdLower = remote.space.spaceId.lowercased()

        var appliedName: String? = nil
        var changed = false
        if remoteWins && currentState.spaceName != cleanName {
            try withThrowingStatement(
                "UPDATE sync_state SET space_name=?, updated_at=? WHERE singleton_id=1;",
                on: writeDB
            ) { st in
                bindText(st, 1, cleanName)
                bindText(st, 2, now)
                try requireDone(st)
            }
            appliedName = cleanName
            changed = true
        }

        let prepState = needsReseal ? "pending_state" : "ready"
        try withThrowingStatement("""
        INSERT INTO sync_items(
            sync_key,entity_kind,item_id,item_key,origin,is_present,is_sensitive,is_protected,
            content_ver_seq,content_ver_device,presence_ver_seq,presence_ver_device,
            local_seq,hub_rev,payload_updated_at_ms,prep_state,prep_error,history_backfill,sync_eligible,updated_at
        ) VALUES(?,'space',?,?,'remote',1,0,1,?,?,?,?,?,?,?, ?,NULL,0,1,?)
        ON CONFLICT(sync_key) DO UPDATE SET
            item_id=excluded.item_id, item_key=excluded.item_key, is_present=1,
            content_ver_seq=excluded.content_ver_seq, content_ver_device=excluded.content_ver_device,
            presence_ver_seq=excluded.presence_ver_seq, presence_ver_device=excluded.presence_ver_device,
            local_seq=MAX(sync_items.local_seq, excluded.local_seq),
            hub_rev=CASE WHEN ?=1 THEN excluded.hub_rev ELSE sync_items.hub_rev END,
            prep_state=excluded.prep_state,
            prep_error=NULL,
            updated_at=excluded.updated_at;
        """, on: writeDB) { st in
            bindText(st, 1, remote.syncKey)
            bindText(st, 2, spaceIdLower)
            bindText(st, 3, wire.itemKey)
            sqlite3_bind_int64(st, 4, mergedContentVer.seq); bindText(st, 5, mergedContentVer.deviceId)
            sqlite3_bind_int64(st, 6, mergedPresenceVer.seq); bindText(st, 7, mergedPresenceVer.deviceId)
            sqlite3_bind_int64(st, 8, localSeq)
            sqlite3_bind_int64(st, 9, sourceTargetId == "hub" ? wire.hubRev : 0)
            sqlite3_bind_int64(st, 10, Self.nowMs())
            bindText(st, 11, prepState)
            bindText(st, 12, now)
            sqlite3_bind_int(st, 13, sourceTargetId == "hub" ? 1 : 0)
            try requireDone(st)
        }
        if !needRepush, let envData = SyncCrypto.strictBase64UrlDecode(wire.envelope) {
            try withThrowingStatement("""
            INSERT INTO sync_item_payloads(sync_key,key_epoch,sealed_deleted,sealed_protected,envelope,envelope_sha256,updated_at)
            VALUES(?,?,?,?,?,?,?)
            ON CONFLICT(sync_key) DO UPDATE SET
                key_epoch=excluded.key_epoch, sealed_deleted=excluded.sealed_deleted,
                sealed_protected=excluded.sealed_protected, envelope=excluded.envelope,
                envelope_sha256=excluded.envelope_sha256, updated_at=excluded.updated_at;
            """, on: writeDB) { st in
                bindText(st, 1, remote.syncKey); sqlite3_bind_int64(st, 2, Int64(wire.keyEpoch))
                sqlite3_bind_int(st, 3, wire.deleted ? 1 : 0); sqlite3_bind_int(st, 4, wire.protected ? 1 : 0)
                bindBlob(st, 5, envData); bindText(st, 6, wire.envelopeSHA256); bindText(st, 7, now)
                try requireDone(st)
            }
        }
        try upsertTargetFactUnlocked(
            syncKey: remote.syncKey, targetId: sourceTargetId,
            confirmedContent: "complete", pushedLocalSeq: needRepush ? 0 : localSeq,
            remoteSeq: wire.seq, pendingCompleteAck: false, lastError: nil, now: now
        )
        return (appliedName, changed, needRepush)
    }

    private func applyInboundGroupUnlocked(
        remote: GroupSnapshotPayload,
        wire: WireSyncItem,
        sourceTargetId: String,
        now: String
    ) throws -> (changed: Bool, needRepush: Bool) {
        let localVer = loadGroupVersionsUnlocked(syncKey: remote.syncKey)
        let (mergedPresent, mergedPresenceVer) = CRDTMerge.mergePresence(
            localPresent: localVer?.isPresent ?? false, localVer: localVer?.versions.presence ?? .init(),
            remotePresent: remote.isPresent, remoteVer: remote.versions.presence
        )
        let remoteContentWins = remote.versions.content >= (localVer?.versions.content ?? .init())
        let mergedContentVer = max(localVer?.versions.content ?? .init(), remote.versions.content)
        let needRepush = (localVer != nil) && (
            mergedPresent != remote.isPresent
            || mergedPresenceVer > remote.versions.presence
            || mergedContentVer > remote.versions.content
        )
        let localChanged = (localVer == nil)
            || mergedPresent != (localVer?.isPresent ?? false)
            || mergedPresenceVer > (localVer?.versions.presence ?? .init())
            || mergedContentVer > (localVer?.versions.content ?? .init())
        let canReuseSealedLocal = !localChanged && hasReadyLocalPayloadUnlocked(syncKey: remote.syncKey, keyEpoch: wire.keyEpoch)
        let needsReseal = needRepush && !canReuseSealedLocal
        let localSeq = needsReseal ? (try nextLocalSeqUnlocked()) : (localVer?.localSeq ?? 0)
        if !mergedPresent {
            try withThrowingStatement("UPDATE clipboard_items SET group_id=NULL WHERE group_id=?;", on: writeDB) { st in
                bindText(st, 1, remote.syncKey); try requireDone(st)
            }
            try withThrowingStatement("DELETE FROM clipboard_groups WHERE id=?;", on: writeDB) { st in
                bindText(st, 1, remote.syncKey); try requireDone(st)
            }
        } else if remoteContentWins, let g = remote.group {
            try withThrowingStatement("""
            INSERT INTO clipboard_groups(id,name,icon,is_hidden,sort_order,created_at,updated_at)
            VALUES(?,?,?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET name=excluded.name,icon=excluded.icon,
                is_hidden=excluded.is_hidden,sort_order=excluded.sort_order,updated_at=excluded.updated_at;
            """, on: writeDB) { st in
                bindText(st, 1, g.id); bindText(st, 2, g.name); bindText(st, 3, g.icon)
                sqlite3_bind_int(st, 4, g.isHidden ? 1 : 0); sqlite3_bind_int64(st, 5, Int64(g.sortOrder))
                bindText(st, 6, g.createdAt); bindText(st, 7, g.updatedAt); try requireDone(st)
            }
        }
        let groupPrepState = needsReseal ? "pending_state" : "ready"
        try withThrowingStatement("""
        INSERT INTO sync_items(
            sync_key,entity_kind,item_id,item_key,origin,is_present,is_sensitive,is_protected,
            content_ver_seq,content_ver_device,presence_ver_seq,presence_ver_device,
            local_seq,hub_rev,payload_updated_at_ms,prep_state,prep_error,history_backfill,sync_eligible,updated_at
        ) VALUES(?,'group',?,?,'remote',?,0,1,?,?,?,?,?,?,?, ?,NULL,0,1,?)
        ON CONFLICT(sync_key) DO UPDATE SET
            item_id=excluded.item_id, item_key=excluded.item_key, is_present=excluded.is_present,
            content_ver_seq=excluded.content_ver_seq, content_ver_device=excluded.content_ver_device,
            presence_ver_seq=excluded.presence_ver_seq, presence_ver_device=excluded.presence_ver_device,
            local_seq=MAX(sync_items.local_seq, excluded.local_seq),
            hub_rev=CASE WHEN ?=1 THEN excluded.hub_rev ELSE sync_items.hub_rev END,
            prep_state=excluded.prep_state,
            prep_error=NULL,
            updated_at=excluded.updated_at;
        """, on: writeDB) { st in
            bindText(st, 1, remote.syncKey); bindOptionalText(st, 2, mergedPresent ? remote.syncKey : nil)
            bindText(st, 3, wire.itemKey); sqlite3_bind_int(st, 4, mergedPresent ? 1 : 0)
            sqlite3_bind_int64(st, 5, mergedContentVer.seq); bindText(st, 6, mergedContentVer.deviceId)
            sqlite3_bind_int64(st, 7, mergedPresenceVer.seq); bindText(st, 8, mergedPresenceVer.deviceId)
            sqlite3_bind_int64(st, 9, localSeq)
            sqlite3_bind_int64(st, 10, sourceTargetId == "hub" ? wire.hubRev : 0)
            sqlite3_bind_int64(st, 11, Self.nowMs())
            bindText(st, 12, groupPrepState)
            bindText(st, 13, now)
            sqlite3_bind_int(st, 14, sourceTargetId == "hub" ? 1 : 0); try requireDone(st)
        }
        if !needRepush, let envData = SyncCrypto.strictBase64UrlDecode(wire.envelope) {
            try withThrowingStatement("""
            INSERT INTO sync_item_payloads(sync_key,key_epoch,sealed_deleted,sealed_protected,envelope,envelope_sha256,updated_at)
            VALUES(?,?,?,?,?,?,?)
            ON CONFLICT(sync_key) DO UPDATE SET
                key_epoch=excluded.key_epoch, sealed_deleted=excluded.sealed_deleted,
                sealed_protected=excluded.sealed_protected, envelope=excluded.envelope,
                envelope_sha256=excluded.envelope_sha256, updated_at=excluded.updated_at;
            """, on: writeDB) { st in
                bindText(st, 1, remote.syncKey); sqlite3_bind_int64(st, 2, Int64(wire.keyEpoch))
                sqlite3_bind_int(st, 3, wire.deleted ? 1 : 0); sqlite3_bind_int(st, 4, wire.protected ? 1 : 0)
                bindBlob(st, 5, envData); bindText(st, 6, wire.envelopeSHA256); bindText(st, 7, now)
                try requireDone(st)
            }
        }
        try upsertTargetFactUnlocked(
            syncKey: remote.syncKey, targetId: sourceTargetId,
            confirmedContent: "complete", pushedLocalSeq: needRepush ? 0 : localSeq,
            remoteSeq: wire.seq, pendingCompleteAck: false, lastError: nil, now: now
        )
        return (true, needRepush)
    }

    private func applyInboundItemUnlocked(
        remote: ItemSnapshotPayload,
        wire: WireSyncItem,
        sourceTargetId: String,
        isHub: Bool,
        keys: DerivedKeys,
        inlineBlobPayloads: [String: Data],
        autoDownloadMaxBytes: Int64,
        now: String
    ) throws -> (ClipboardItem?, String, Bool, Bool) {
        let localSnap = loadLocalItemSnapshotUnlocked(syncKey: remote.syncKey)
        // 自身转敏外发的远端墓碑回声（Hub 回读或 LAN 折返）：禁止物理删除本机应保留的敏感卡片
        if let localSnap,
           !remote.isPresent,
           remote.versions.presence == localSnap.versions.presence,
           let flags = loadSyncItemSensitiveFlagsUnlocked(syncKey: remote.syncKey),
           flags.isPresent, flags.isSensitive, !flags.syncEligible {
            if isHub {
                try withThrowingStatement("UPDATE sync_items SET hub_rev=?, updated_at=? WHERE sync_key=?;", on: writeDB) { st in
                    sqlite3_bind_int64(st, 1, wire.hubRev); bindText(st, 2, now); bindText(st, 3, remote.syncKey); try requireDone(st)
                }
            }
            let seq = loadSyncItemLocalSeqUnlocked(syncKey: remote.syncKey)
            try upsertTargetFactUnlocked(
                syncKey: remote.syncKey, targetId: sourceTargetId,
                confirmedContent: "complete", pushedLocalSeq: seq,
                remoteSeq: wire.seq, pendingCompleteAck: false, lastError: nil, now: now
            )
            return (nil, "complete", false, false)
        }
        let merged = localSnap.map { CRDTMerge.mergeItemSnapshots(local: $0, remote: remote) } ?? remote
        let needRepush = localSnap != nil && Self.snapshotNeedsRepush(merged: merged, remote: remote)
        let localChanged = localSnap.map { Self.snapshotNeedsRepush(merged: merged, remote: $0) } ?? true
        let canReuseSealedLocal = !localChanged && hasReadyLocalPayloadUnlocked(syncKey: remote.syncKey, keyEpoch: keys.keyEpoch)
        let needsReseal = needRepush && !canReuseSealedLocal
        let existingLocalSeq = loadSyncItemLocalSeqUnlocked(syncKey: remote.syncKey)
        let nextLocalSeq = needsReseal ? (try nextLocalSeqUnlocked()) : existingLocalSeq

        var liveItem: ClipboardItem? = nil
        var allRequiredLocal = true
        var needsBlobPull = false
        let availSet = Set(wire.availableBlobIds)

        if !merged.isPresent {
            try withThrowingStatement("DELETE FROM clipboard_items WHERE sync_key=?;", on: writeDB) { st in
                bindText(st, 1, remote.syncKey); try requireDone(st)
            }
        } else if let body = merged.item {
            if let app = body.sourceApp {
                try withThrowingStatement("""
                INSERT INTO clipboard_apps(id,name,icon_hash,accent_start,accent_end,platform,created_at,updated_at)
                VALUES(?,?,?,?,?,?,?,?)
                ON CONFLICT(id) DO UPDATE SET name=excluded.name,
                    icon_hash=COALESCE(excluded.icon_hash,clipboard_apps.icon_hash),
                    accent_start=excluded.accent_start, accent_end=excluded.accent_end,
                    platform=excluded.platform, updated_at=excluded.updated_at;
                """, on: writeDB) { st in
                    bindText(st, 1, app.id); bindText(st, 2, app.name); bindOptionalText(st, 3, app.iconHash)
                    bindText(st, 4, app.accentStart); bindText(st, 5, app.accentEnd)
                    bindText(st, 6, app.platform); bindText(st, 7, now); bindText(st, 8, now); try requireDone(st)
                }
            }

            var resolvedContent = body.content
            if body.kind == "files", resolvedContent.isEmpty {
                let fallbackName = merged.blobs.first(where: { !$0.optional })?.fileName ?? body.summary
                if !fallbackName.isEmpty, let data = try? JSONEncoder().encode([fallbackName]), let json = String(data: data, encoding: .utf8) {
                    resolvedContent = json
                }
            }
            var resolvedThumb: String? = nil
            var resolvedWidth = body.width
            var resolvedHeight = body.height
            var resolvedRemoteState: String? = nil

            let existingBlobs = Dictionary(uniqueKeysWithValues: loadBlobsForSyncKeyUnlocked(syncKey: remote.syncKey).map { ($0.blobId, $0) })

            for desc in merged.blobs {
                var localReady = existingBlobs[desc.blobId]?.localAvailable ?? false

                if !localReady, let inlineCipher = inlineBlobPayloads[desc.blobId] {
                    if let plain = try? SyncCrypto.openEnvelope(
                        envelope: inlineCipher, encKey: keys.encKey,
                        maximumPlaintextBytes: ProtocolV3.blobChunkBytes,
                        aadBuilder: { flags in
                            SyncCrypto.blobChunkAAD(
                                spaceId: keys.spaceId, keyEpoch: keys.keyEpoch,
                                blobId: desc.blobId, chunkIndex: 0, chunkCount: 1, flags: flags
                            )
                        }
                    ).0, SyncCrypto.sha256Hex(plain) == desc.plaintextSHA256 {
                        if desc.role == "source_icon" {
                            let rel = "app-icons/\(desc.plaintextSHA256).png"
                            let url = dataDir.appendingPathComponent(rel)
                            try? plain.write(to: url, options: .atomic)
                            localReady = true
                        } else if desc.role == "image" {
                            let rel = "images/\(desc.plaintextSHA256).png"
                            let url = dataDir.appendingPathComponent(rel)
                            try? plain.write(to: url, options: .atomic)
                            localReady = true
                            resolvedContent = rel
                            if let thumb = ClipboardEngine.makeThumbnail(imageData: plain, sourceRevision: SyncCrypto.uuidV7(), dataDirectory: dataDir) {
                                resolvedThumb = thumb.relativePath
                                if thumb.width > 0 { resolvedWidth = thumb.width }
                                if thumb.height > 0 { resolvedHeight = thumb.height }
                            }
                        }
                    }
                }

                if !desc.optional && !localReady {
                    allRequiredLocal = false
                    resolvedRemoteState = "available"
                    // 仅当本次来源确实持有该主 Blob 时才置 needs_blob_pull，避免 Hub 淘汰广播(available=[])复活死循环
                    if availSet.contains(desc.blobId),
                       (desc.role == "image" || (autoDownloadMaxBytes > 0 && desc.plaintextBytes <= autoDownloadMaxBytes)) {
                        needsBlobPull = true
                    }
                }
            }

            var existingRow: (id: String, content: String, thumb: String?, remoteState: String?)?
            try withThrowingStatement("SELECT id,content,thumbnail_file,remote_file_state FROM clipboard_items WHERE sync_key=? LIMIT 1;", on: writeDB) { st in
                bindText(st, 1, remote.syncKey)
                if sqlite3_step(st) == SQLITE_ROW {
                    existingRow = (colText(st, 0), colText(st, 1), colOptionalText(st, 2), colOptionalText(st, 3))
                }
            }
            if let existingRow, body.kind != "text", existingRow.remoteState == nil {
                resolvedContent = existingRow.content
                resolvedThumb = existingRow.thumb ?? resolvedThumb
                resolvedRemoteState = nil
                allRequiredLocal = true
                needsBlobPull = false
            }

            let rowId = existingRow?.id ?? SyncCrypto.uuidV7()
            let subKind = body.subKind.flatMap(ClipboardSubKind.init(rawValue:))
            let rich = (body.kind == "text" && (subKind == .html || subKind == .rtf) && !(body.richContent?.isEmpty ?? true)) ? body.richContent : nil
            let safeSubKind: ClipboardSubKind? = (rich == nil && (subKind == .html || subKind == .rtf)) ? nil : subKind

            try withThrowingStatement("""
            INSERT INTO clipboard_items(
                id,sync_key,kind,sub_kind,group_id,source_app_id,source_revision,
                content_device_id,content_device_name,updated_by_device_id,
                content,rich_content,content_hash,perceptual_hash,summary,text_char_count,
                search_text,file_types,size_bytes,width,height,thumbnail_file,use_count,
                is_favorite,is_pinned,is_sensitive,note,remote_file_state,platform,
                created_at,updated_at,meta_updated_at
            ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(sync_key) DO UPDATE SET
                sub_kind=excluded.sub_kind, group_id=excluded.group_id,
                source_app_id=COALESCE(excluded.source_app_id,clipboard_items.source_app_id),
                content_device_id=excluded.content_device_id,
                content_device_name=excluded.content_device_name,
                updated_by_device_id=excluded.updated_by_device_id,
                content=CASE WHEN clipboard_items.kind='text' OR clipboard_items.remote_file_state IS NOT NULL THEN excluded.content ELSE clipboard_items.content END,
                rich_content=excluded.rich_content,
                summary=excluded.summary, text_char_count=excluded.text_char_count,
                search_text=excluded.search_text, file_types=COALESCE(excluded.file_types,clipboard_items.file_types),
                size_bytes=MAX(clipboard_items.size_bytes,excluded.size_bytes),
                width=COALESCE(excluded.width,clipboard_items.width),
                height=COALESCE(excluded.height,clipboard_items.height),
                thumbnail_file=COALESCE(excluded.thumbnail_file,clipboard_items.thumbnail_file),
                use_count=MAX(clipboard_items.use_count,excluded.use_count),
                is_favorite=excluded.is_favorite, is_pinned=excluded.is_pinned,
                is_sensitive=excluded.is_sensitive, note=excluded.note,
                remote_file_state=CASE WHEN clipboard_items.remote_file_state IS NULL AND excluded.remote_file_state IS NOT NULL AND clipboard_items.kind<>'text' THEN NULL ELSE excluded.remote_file_state END,
                created_at=MIN(clipboard_items.created_at,excluded.created_at),
                updated_at=MAX(clipboard_items.updated_at,excluded.updated_at),
                meta_updated_at=MAX(clipboard_items.meta_updated_at,excluded.meta_updated_at);
            """, on: writeDB) { st in
                bindText(st, 1, rowId); bindText(st, 2, remote.syncKey); bindText(st, 3, body.kind)
                bindOptionalText(st, 4, safeSubKind?.rawValue); bindOptionalText(st, 5, body.groupId)
                bindOptionalText(st, 6, body.sourceApp?.id); bindText(st, 7, SyncCrypto.uuidV7())
                bindText(st, 8, body.contentDeviceId); bindText(st, 9, body.contentDeviceName)
                bindText(st, 10, body.updatedByDeviceId); bindText(st, 11, resolvedContent)
                bindOptionalText(st, 12, rich); bindText(st, 13, body.contentHash)
                bindOptionalText(st, 14, nil); bindText(st, 15, body.summary)
                sqlite3_bind_int64(st, 16, Int64(max(0, body.textCharCount)))
                bindOptionalText(st, 17, body.searchText); bindOptionalText(st, 18, body.fileTypes)
                sqlite3_bind_int64(st, 19, max(0, body.sizeBytes))
                bindOptionalInt(st, 20, resolvedWidth); bindOptionalInt(st, 21, resolvedHeight)
                bindOptionalText(st, 22, resolvedThumb); sqlite3_bind_int64(st, 23, Int64(max(0, body.useCount)))
                sqlite3_bind_int(st, 24, body.isFavorite ? 1 : 0)
                sqlite3_bind_int(st, 25, body.isPinned ? 1 : 0)
                sqlite3_bind_int(st, 26, body.isSensitive ? 1 : 0)
                bindOptionalText(st, 27, body.note)
                bindOptionalText(st, 28, resolvedRemoteState); bindText(st, 29, body.platform)
                bindText(st, 30, body.createdAt); bindText(st, 31, body.updatedAt); bindText(st, 32, body.metaUpdatedAt)
                try requireDone(st)
            }
            liveItem = loadItemBySyncKeyUnlocked(syncKey: remote.syncKey)
        }

        let isProt = merged.isPresent && ((merged.item?.isPinned ?? false) || (merged.item?.isFavorite ?? false))
        let isSens = merged.item?.isSensitive ?? false
        let localState = allRequiredLocal ? (merged.item?.kind == "files" && localSnap != nil ? "external" : "managed") : "metadata"
        let prepState = needsReseal ? "pending_state" : "ready"
        let liveRowId: String? = merged.isPresent ? liveItem?.id : nil

        try withThrowingStatement("""
        INSERT INTO sync_items(
            sync_key,entity_kind,item_id,item_key,origin,is_present,is_sensitive,is_protected,
            content_ver_seq,content_ver_device,presence_ver_seq,presence_ver_device,
            favorite_ver_seq,favorite_ver_device,pinned_ver_seq,pinned_ver_device,
            note_ver_seq,note_ver_device,group_ref_ver_seq,group_ref_ver_device,
            sensitive_ver_seq,sensitive_ver_device,
            local_seq,hub_rev,payload_updated_at_ms,prep_state,prep_error,
            history_backfill,sync_eligible,cloud_blob_policy,local_state,needs_blob_pull,updated_at
        ) VALUES(?,'item',?,?,'remote',?,?,?,
            ?,?,?,?,?,?,?,?,?,?,?,?,?,?,
            ?,?,?,?,NULL,0,1,'defer',?,?,?)
        ON CONFLICT(sync_key) DO UPDATE SET
            item_id=excluded.item_id, item_key=excluded.item_key,
            is_present=excluded.is_present, is_sensitive=excluded.is_sensitive, is_protected=excluded.is_protected,
            content_ver_seq=excluded.content_ver_seq, content_ver_device=excluded.content_ver_device,
            presence_ver_seq=excluded.presence_ver_seq, presence_ver_device=excluded.presence_ver_device,
            favorite_ver_seq=excluded.favorite_ver_seq, favorite_ver_device=excluded.favorite_ver_device,
            pinned_ver_seq=excluded.pinned_ver_seq, pinned_ver_device=excluded.pinned_ver_device,
            note_ver_seq=excluded.note_ver_seq, note_ver_device=excluded.note_ver_device,
            group_ref_ver_seq=excluded.group_ref_ver_seq, group_ref_ver_device=excluded.group_ref_ver_device,
            sensitive_ver_seq=excluded.sensitive_ver_seq, sensitive_ver_device=excluded.sensitive_ver_device,
            local_seq=MAX(sync_items.local_seq, excluded.local_seq),
            hub_rev=CASE WHEN ?=1 THEN excluded.hub_rev ELSE sync_items.hub_rev END,
            payload_updated_at_ms=excluded.payload_updated_at_ms,
            prep_state=excluded.prep_state,
            prep_error=NULL,
            local_state=CASE WHEN sync_items.local_state IN ('managed','external') AND excluded.local_state='metadata' THEN sync_items.local_state ELSE excluded.local_state END,
            needs_blob_pull=CASE WHEN excluded.is_present=0 OR sync_items.local_state IN ('managed','external') OR excluded.local_state IN ('managed','external') THEN 0 ELSE MAX(sync_items.needs_blob_pull, excluded.needs_blob_pull) END,
            updated_at=excluded.updated_at;
        """, on: writeDB) { st in
            bindText(st, 1, remote.syncKey); bindOptionalText(st, 2, liveRowId)
            bindText(st, 3, wire.itemKey)
            sqlite3_bind_int(st, 4, merged.isPresent ? 1 : 0)
            sqlite3_bind_int(st, 5, isSens ? 1 : 0)
            sqlite3_bind_int(st, 6, isProt ? 1 : 0)
            sqlite3_bind_int64(st, 7, merged.versions.content.seq); bindText(st, 8, merged.versions.content.deviceId)
            sqlite3_bind_int64(st, 9, merged.versions.presence.seq); bindText(st, 10, merged.versions.presence.deviceId)
            sqlite3_bind_int64(st, 11, merged.versions.favorite.seq); bindText(st, 12, merged.versions.favorite.deviceId)
            sqlite3_bind_int64(st, 13, merged.versions.pinned.seq); bindText(st, 14, merged.versions.pinned.deviceId)
            sqlite3_bind_int64(st, 15, merged.versions.note.seq); bindText(st, 16, merged.versions.note.deviceId)
            sqlite3_bind_int64(st, 17, merged.versions.groupRef.seq); bindText(st, 18, merged.versions.groupRef.deviceId)
            sqlite3_bind_int64(st, 19, merged.versions.sensitive.seq); bindText(st, 20, merged.versions.sensitive.deviceId)
            sqlite3_bind_int64(st, 21, nextLocalSeq)
            sqlite3_bind_int64(st, 22, isHub ? wire.hubRev : 0)
            sqlite3_bind_int64(st, 23, Self.nowMs())
            bindText(st, 24, prepState)
            bindText(st, 25, localState)
            sqlite3_bind_int(st, 26, needsBlobPull ? 1 : 0)
            bindText(st, 27, now)
            sqlite3_bind_int(st, 28, isHub ? 1 : 0)
            try requireDone(st)
        }

        if !needRepush, let envData = SyncCrypto.strictBase64UrlDecode(wire.envelope) {
            try withThrowingStatement("""
            INSERT INTO sync_item_payloads(sync_key,key_epoch,sealed_deleted,sealed_protected,envelope,envelope_sha256,updated_at)
            VALUES(?,?,?,?,?,?,?)
            ON CONFLICT(sync_key) DO UPDATE SET
                key_epoch=excluded.key_epoch, sealed_deleted=excluded.sealed_deleted,
                sealed_protected=excluded.sealed_protected, envelope=excluded.envelope,
                envelope_sha256=excluded.envelope_sha256, updated_at=excluded.updated_at;
            """, on: writeDB) { st in
                bindText(st, 1, remote.syncKey); sqlite3_bind_int64(st, 2, Int64(wire.keyEpoch))
                sqlite3_bind_int(st, 3, wire.deleted ? 1 : 0); sqlite3_bind_int(st, 4, wire.protected ? 1 : 0)
                bindBlob(st, 5, envData); bindText(st, 6, wire.envelopeSHA256); bindText(st, 7, now)
                try requireDone(st)
            }
        }

        if merged.isPresent {
            let existingBlobs = Dictionary(uniqueKeysWithValues: loadBlobsForSyncKeyUnlocked(syncKey: remote.syncKey).map { ($0.blobId, $0) })
            for desc in merged.blobs {
                let prev = existingBlobs[desc.blobId]
                var localPath = prev?.localPath
                var localReady = prev?.localAvailable ?? false
                if !localReady, inlineBlobPayloads[desc.blobId] != nil {
                    if desc.role == "source_icon" {
                        localPath = dataDir.appendingPathComponent("app-icons/\(desc.plaintextSHA256).png").path
                        localReady = FileManager.default.fileExists(atPath: localPath!)
                    } else if desc.role == "image" {
                        localPath = dataDir.appendingPathComponent("images/\(desc.plaintextSHA256).png").path
                        localReady = FileManager.default.fileExists(atPath: localPath!)
                    }
                }
                let cloudReady = isHub ? availSet.contains(desc.blobId) : false
                try upsertSyncBlobUnlocked(
                    StoredSyncBlob(
                        syncKey: remote.syncKey, blobId: desc.blobId, role: desc.role, optional: desc.optional,
                        plaintextSHA256: desc.plaintextSHA256, chunkHashes: prev?.chunkHashes ?? [],
                        plaintextBytes: desc.plaintextBytes, ciphertextBytes: desc.ciphertextBytes,
                        chunkSize: desc.chunkSize, chunkCount: desc.chunkCount, isZip: desc.isZip,
                        fileName: desc.fileName, localPath: localPath,
                        cloudAvailable: cloudReady, localAvailable: localReady
                    ),
                    syncKey: remote.syncKey, authoritativeCloud: isHub, now: now
                )
            }
        }

        let contentActuallyChanged: Bool = {
            guard merged.isPresent, let m = merged.item else { return false }
            guard let localSnap, localSnap.isPresent, let l = localSnap.item else { return true }
            if m.kind == "text" {
                return l.content != m.content || l.richContent != m.richContent || l.subKind != m.subKind
            }
            let localPrimary = localSnap.blobs.first(where: { !$0.optional })?.blobId
            let mergedPrimary = merged.blobs.first(where: { !$0.optional })?.blobId
            return localPrimary != mergedPrimary
        }()

        let confirmedForSource: String
        if !merged.isPresent || merged.blobs.filter({ !$0.optional }).isEmpty {
            confirmedForSource = "complete"
        } else if isHub {
            let allReqOnHub = merged.blobs.filter { !$0.optional }.allSatisfy { availSet.contains($0.blobId) }
            confirmedForSource = allReqOnHub ? "complete" : "metadata"
        } else {
            // 严格仅按对端实际宣称持有的 Blob 判定 complete，绝不用本机 allRequiredLocal 冒充对端已下载；
            // 若内容未变且此前已确认 complete（例如对端已外置保存 external），则保留 complete 不倒退。
            let peerHasAllReq = merged.blobs.filter { !$0.optional }.allSatisfy { availSet.contains($0.blobId) }
            var alreadyConfirmedComplete = false
            if !peerHasAllReq && !contentActuallyChanged {
                withStatement("SELECT confirmed_content FROM sync_item_targets WHERE sync_key=? AND target_id=? LIMIT 1;", on: writeDB) { st in
                    bindText(st, 1, remote.syncKey); bindText(st, 2, sourceTargetId)
                    if sqlite3_step(st) == SQLITE_ROW {
                        alreadyConfirmedComplete = (colText(st, 0) == "complete")
                    }
                }
            }
            confirmedForSource = (peerHasAllReq || alreadyConfirmedComplete) ? "complete" : "metadata"
        }

        try upsertTargetFactUnlocked(
            syncKey: remote.syncKey, targetId: sourceTargetId,
            confirmedContent: confirmedForSource,
            pushedLocalSeq: needRepush ? 0 : nextLocalSeq,
            remoteSeq: wire.seq, pendingCompleteAck: false, lastError: nil, now: now
        )

        let lanAckStatus = allRequiredLocal ? "complete" : "metadata"
        let authoredByRemote = !localDeviceId.isEmpty
            && remote.versions.content.deviceId.lowercased() != localDeviceId.lowercased()
            && (liveItem?.contentDeviceId.lowercased() != localDeviceId.lowercased())
        let isFreshLiveItem = liveItem.map { abs(Date().timeIntervalSince($0.updatedAt)) <= 60 } ?? false
        let committedCandidate: ClipboardItem? = (merged.isPresent && contentActuallyChanged && authoredByRemote && isFreshLiveItem) ? liveItem : nil
        return (committedCandidate, lanAckStatus, true, needRepush)
    }

    static func snapshotNeedsRepush(merged: ItemSnapshotPayload, remote: ItemSnapshotPayload) -> Bool {
        if merged.isPresent != remote.isPresent || merged.versions != remote.versions { return true }
        if merged.blobs.map(\.blobId) != remote.blobs.map(\.blobId) { return true }
        guard merged.isPresent else { return false }
        guard let m = merged.item, let r = remote.item else { return merged.item != nil }
        if m.isFavorite != r.isFavorite || m.isPinned != r.isPinned || m.note != r.note
            || m.groupId != r.groupId || m.isSensitive != r.isSensitive {
            return true
        }
        if m.kind == "text" && (m.content != r.content || m.richContent != r.richContent || m.subKind != r.subKind) {
            return true
        }
        return false
    }
}
