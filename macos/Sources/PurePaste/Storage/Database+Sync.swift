import Foundation
import SQLite3

// MARK: - 密文快照准备、零合成待推谓词与 7 字段 CRDT 入站合并

extension Database {
    /// 扫描 prep_state='pending_state' 的条目，生成并加密 v3 快照写入 sync_item_payloads（含 sealed_deleted / sealed_protected）。
    func preparePendingSnapshots(keys: DerivedKeys, limit: Int = 64) throws -> Int {
        try writeQueue.sync {
            var count = 0
            try transaction {
                let candidates = try queryThrowing("""
                SELECT sync_key,entity_kind,item_id,is_present,is_sensitive,sync_eligible,is_protected,
                       content_ver_seq,content_ver_device,presence_ver_seq,presence_ver_device,
                       favorite_ver_seq,favorite_ver_device,pinned_ver_seq,pinned_ver_device,
                       note_ver_seq,note_ver_device,group_ref_ver_seq,group_ref_ver_device,
                       sensitive_ver_seq,sensitive_ver_device
                FROM sync_items
                WHERE prep_state='pending_state'
                ORDER BY history_backfill ASC, local_seq ASC
                LIMIT ?;
                """, [.int(limit)], on: writeDB) { r in
                    (
                        syncKey: r.text(0), entityKind: r.text(1), itemId: r.optText(2),
                        isPresent: r.bool(3), isSensitive: r.bool(4),
                        syncEligible: r.bool(5), isProtected: r.bool(6),
                        versions: CRDTItemVersions(
                            content: .init(seq: r.int64(7), deviceId: r.text(8)),
                            presence: .init(seq: r.int64(9), deviceId: r.text(10)),
                            favorite: .init(seq: r.int64(11), deviceId: r.text(12)),
                            pinned: .init(seq: r.int64(13), deviceId: r.text(14)),
                            note: .init(seq: r.int64(15), deviceId: r.text(16)),
                            groupRef: .init(seq: r.int64(17), deviceId: r.text(18)),
                            sensitive: .init(seq: r.int64(19), deviceId: r.text(20))
                        )
                    )
                }

                let now = Self.timestamp(Date())
                for c in candidates {
                    let itemKey = SyncCrypto.itemKey(syncKey: c.syncKey, itemKeySecret: keys.itemKeySecret)
                    let plaintext: Data
                    // 若已同步过的条目被标记为敏感且关闭敏感同步（sync_eligible=0 且曾推送过），对远端密封一条墓碑
                    let sealAsRemoteTombstone = c.entityKind == "item" && c.isPresent && c.isSensitive && !c.syncEligible && hasEverSyncedUnlocked(syncKey: c.syncKey)
                    let deleted = (c.entityKind == "space" || c.entityKind == "member") ? false : (!c.isPresent || sealAsRemoteTombstone)
                    let protected = (c.entityKind == "group" || c.entityKind == "space" || c.entityKind == "member") ? true : (!deleted && c.isProtected)

                    if c.entityKind == "member" {
                        let state = try readSyncStateUnlocked()
                        let targetId = (c.itemId ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        let peers = listActivePeersUnlocked(on: writeDB)
                        guard let identity = localIdentity,
                              let peer = peers.first(where: { $0.deviceId == targetId }),
                              peer.deviceId != localDeviceId.lowercased() else {
                            try exec("DELETE FROM sync_items WHERE sync_key=?;", [.text(c.syncKey)])
                            continue
                        }
                        let signed = try buildSignedMemberRecord(
                            identity: identity, spaceId: state.spaceId, keyEpoch: state.keyEpoch,
                            targetDeviceId: peer.deviceId, targetDeviceName: peer.deviceName,
                            targetPlatform: peer.platform, targetSPKI: peer.tlsSPKISHA256, now: now
                        )
                        let snap = MemberSnapshotPayload(
                            syncKey: c.syncKey, isPresent: true,
                            versions: CRDTGroupVersions(content: c.versions.content, presence: c.versions.presence),
                            member: signed, blobs: []
                        )
                        plaintext = try JSONEncoder.protocolV3.encode(snap)
                    } else if c.entityKind == "space" {
                        let state = try readSyncStateUnlocked()
                        let sid = state.spaceId.lowercased()
                        guard !sid.isEmpty, c.syncKey == SyncCrypto.spaceSyncKey(spaceId: sid) else {
                            try markPrepErrorUnlocked(syncKey: c.syncKey, error: "space_sync_key_mismatch", now: now)
                            continue
                        }
                        let cleanName = String(state.spaceName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
                        let snap = SpaceSnapshotPayload(
                            syncKey: c.syncKey, isPresent: true,
                            versions: CRDTGroupVersions(content: c.versions.content, presence: c.versions.presence),
                            space: SnapshotSpaceBody(spaceId: sid, name: cleanName.isEmpty ? "我的同步空间" : cleanName, updatedAt: now),
                            blobs: []
                        )
                        plaintext = try JSONEncoder.protocolV3.encode(snap)
                    } else if c.entityKind == "group" {
                        let groupBody: SnapshotGroupBody? = c.isPresent ? loadGroupBodyUnlocked(groupId: c.syncKey) : nil
                        let snap = GroupSnapshotPayload(
                            syncKey: c.syncKey, isPresent: c.isPresent && groupBody != nil,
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
                        let blobs = loadBlobsUnlocked(syncKey: c.syncKey, on: writeDB)
                            .sorted { $0.blobId < $1.blobId }
                            .map {
                                SnapshotBlobDescriptor(
                                    blobId: $0.blobId, role: $0.role, optional: $0.optional,
                                    plaintextSHA256: $0.plaintextSHA256, plaintextBytes: $0.plaintextBytes,
                                    ciphertextBytes: $0.ciphertextBytes, chunkSize: $0.chunkSize,
                                    chunkCount: $0.chunkCount, isZip: $0.isZip, fileName: $0.fileName
                                )
                            }
                        plaintext = try JSONEncoder.protocolV3.encode(ItemSnapshotPayload(
                            syncKey: c.syncKey, isPresent: true, versions: c.versions, item: body, blobs: blobs
                        ))
                    } else {
                        plaintext = try JSONEncoder.protocolV3.encode(ItemSnapshotPayload(
                            syncKey: c.syncKey, isPresent: false, versions: c.versions, item: nil, blobs: []
                        ))
                    }

                    if plaintext.count > ProtocolV3.snapshotPlaintextLimit {
                        try markPrepErrorUnlocked(syncKey: c.syncKey, error: "payload_too_large", now: now)
                        continue
                    }

                    let envelope = try SyncCrypto.sealEnvelopeAutoCompress(
                        plaintext: plaintext, encKey: keys.encKey, allowCompress: true,
                        aadBuilder: { flags in
                            SyncCrypto.itemSnapshotAAD(
                                spaceId: keys.spaceId, keyEpoch: keys.keyEpoch,
                                itemKey: itemKey, entityKind: c.entityKind,
                                deleted: deleted, protected: protected, flags: flags
                            )
                        }
                    )
                    try upsertSyncItemPayloadUnlocked(
                        syncKey: c.syncKey, keyEpoch: keys.keyEpoch, deleted: deleted, protected: protected,
                        envelope: envelope, envelopeSHA256: SyncCrypto.sha256Hex(envelope), now: now
                    )
                    try exec(
                        "UPDATE sync_items SET item_key=?, prep_state='ready', prep_error=NULL, updated_at=? WHERE sync_key=?;",
                        [.text(itemKey), .text(now), .text(c.syncKey)]
                    )
                    count += 1
                }
            }
            return count
        }
    }

    private func hasEverSyncedUnlocked(syncKey: String) -> Bool {
        queryOne("""
        SELECT 1 FROM sync_items WHERE sync_key=? AND (hub_rev > 0 OR EXISTS (SELECT 1 FROM sync_item_targets t WHERE t.sync_key=? AND t.pushed_local_seq > 0)) LIMIT 1;
        """, [.text(syncKey), .text(syncKey)], on: writeDB) { _ in true } ?? false
    }

    /// 过滤当前仍可读的本地 Blob，并收集已缺失项待读锁释放后批量惰性自愈。
    private static func filterReadableLocalBlobs(
        _ blobs: [StoredSyncBlob],
        missing: inout [(syncKey: String, blobId: String)]
    ) -> [StoredSyncBlob] {
        var readable: [StoredSyncBlob] = []
        readable.reserveCapacity(blobs.count)
        for blob in blobs where blob.localAvailable {
            if isLocalBlobReadable(blob) {
                readable.append(blob)
            } else {
                missing.append((blob.syncKey, blob.blobId))
            }
        }
        return readable
    }

    /// 零合成待发数学谓词查询：实时派生某目标待推送条目，含不可变 sync_eligible 与敏感过滤开关。
    func pendingPushCandidates(targetId: String, syncSensitive: Bool, limit: Int = 50, includeMembers: Bool = false) -> [PendingPushCandidate] {
        // 先在 readQueue 内完成纯 SQLite 读取，释放读锁后再做磁盘 stat 与惰性自愈，避免阻塞 UI 读队列
        let rawRows = readQueue.sync {
            let now = Self.timestamp(Date())
            return query("""
            SELECT si.sync_key, si.item_key, si.entity_kind, p.key_epoch, si.hub_rev, si.local_seq,
                   p.sealed_deleted, p.sealed_protected, p.envelope, p.envelope_sha256
            FROM sync_items si
            JOIN sync_item_payloads p ON p.sync_key=si.sync_key
            LEFT JOIN sync_item_targets t ON t.sync_key=si.sync_key AND t.target_id=?
            WHERE si.prep_state='ready'
              AND si.item_key IS NOT NULL
              AND (?=1 OR si.entity_kind <> 'member')
              AND (si.sync_eligible=1 OR p.sealed_deleted=1)
              AND (si.is_sensitive=0 OR ?=1 OR p.sealed_deleted=1)
              AND si.local_seq > COALESCE(t.pushed_local_seq, 0)
              AND (t.next_retry_at IS NULL OR t.next_retry_at <= ?)
            ORDER BY si.history_backfill ASC, si.local_seq ASC
            LIMIT ?;
            """, [.text(targetId), .bool(includeMembers), .bool(syncSensitive), .text(now), .int(max(1, min(limit, ProtocolV3.syncBatchCount)))], on: readDB) { r in
                let syncKey = r.text(0)
                let deleted = r.bool(6)
                let blobs = deleted ? [] : loadBlobsUnlocked(syncKey: syncKey, on: readDB)
                return (
                    syncKey: syncKey, itemKey: r.text(1), entityKind: r.text(2),
                    keyEpoch: r.int(3), hubRev: r.int64(4), localSeq: r.int64(5),
                    deleted: deleted, protected: r.bool(7),
                    envelope: r.blob(8), envelopeSHA256: r.text(9),
                    blobs: blobs
                )
            }
        }
        var missingBlobs: [(syncKey: String, blobId: String)] = []
        let candidates = rawRows.map { row in
            let readable = Self.filterReadableLocalBlobs(row.blobs, missing: &missingBlobs)
            return PendingPushCandidate(
                syncKey: row.syncKey, itemKey: row.itemKey, entityKind: row.entityKind,
                keyEpoch: row.keyEpoch, hubRev: row.hubRev, localSeq: row.localSeq,
                deleted: row.deleted, protected: row.protected,
                envelope: row.envelope, envelopeSHA256: row.envelopeSHA256,
                blobIds: row.blobs.map(\.blobId).sorted(),
                requiredBlobIds: row.blobs.filter { !$0.optional }.map(\.blobId).sorted(),
                availableBlobIds: readable.map(\.blobId).sorted(),
                inlineCandidates: readable.filter { $0.plaintextBytes <= Int64(ProtocolV3.inlineBlobLimit) && $0.chunkCount == 1 }
            )
        }
        markBlobsLocalUnavailable(missingBlobs)
        return candidates
    }

    /// 供 LAN 响应拉取：返回 local_seq > afterSeq 且 <= preWriteLatestSeq（倒序）的就绪快照，严格遵循 sync_eligible。
    func localPullItems(afterSeq: Int64, beforeSeq: Int64?, maxSeq: Int64, syncSensitive: Bool, limit: Int, includeMembers: Bool = false) -> ([WireSyncItem], Int64?, Bool, [StoredSyncBlob]) {
        let cappedLimit = max(1, min(limit, 50))
        var upper = maxSeq
        if let beforeSeq, beforeSeq > 0 { upper = min(upper, beforeSeq - 1) }
        guard upper > afterSeq else { return ([], nil, false, []) }
        // 先在 readQueue 内完成纯 SQLite 读取，释放读锁后再做磁盘 stat 与惰性自愈，避免阻塞 UI 读队列
        let (rawRows, hasMore) = readQueue.sync {
            var rows = query("""
            SELECT si.local_seq, si.sync_key, si.item_key, si.entity_kind, p.key_epoch, si.hub_rev,
                   p.sealed_deleted, p.sealed_protected, p.envelope, p.envelope_sha256, si.updated_at
            FROM sync_items si
            JOIN sync_item_payloads p ON p.sync_key=si.sync_key
            WHERE si.prep_state='ready' AND si.item_key IS NOT NULL
              AND (?=1 OR si.entity_kind <> 'member')
              AND (si.sync_eligible=1 OR p.sealed_deleted=1)
              AND (si.is_sensitive=0 OR ?=1 OR p.sealed_deleted=1)
              AND si.local_seq > ? AND si.local_seq <= ?
            ORDER BY si.local_seq DESC
            LIMIT ?;
            """, [.bool(includeMembers), .bool(syncSensitive), .int64(afterSeq), .int64(upper), .int(cappedLimit + 1)], on: readDB) { r in
                let syncKey = r.text(1)
                let deleted = r.bool(6)
                let blobs = deleted ? [] : loadBlobsUnlocked(syncKey: syncKey, on: readDB)
                return (
                    seq: r.int64(0), itemKey: r.text(2), entityKind: r.text(3),
                    keyEpoch: r.int(4), hubRev: r.int64(5),
                    deleted: deleted, protected: r.bool(7),
                    envelope: r.blob(8), envelopeSHA256: r.text(9), updatedAt: r.text(10),
                    blobs: blobs
                )
            }
            let more = rows.count > cappedLimit
            if more { rows = Array(rows.prefix(cappedLimit)) }
            return (rows, more)
        }
        guard !rawRows.isEmpty else { return ([], nil, false, []) }
        var missingBlobs: [(syncKey: String, blobId: String)] = []
        var items: [WireSyncItem] = []
        var inlineBlobs: [StoredSyncBlob] = []
        items.reserveCapacity(rawRows.count)
        for row in rawRows {
            let readable = Self.filterReadableLocalBlobs(row.blobs, missing: &missingBlobs)
            items.append(WireSyncItem(
                seq: row.seq, itemKey: row.itemKey, entityKind: row.entityKind,
                keyEpoch: row.keyEpoch, hubRev: row.hubRev,
                deleted: row.deleted, protected: row.protected,
                blobIds: row.blobs.map(\.blobId).sorted(),
                requiredBlobIds: row.blobs.filter { !$0.optional }.map(\.blobId).sorted(),
                availableBlobIds: readable.map(\.blobId).sorted(),
                envelope: SyncCrypto.base64UrlEncode(row.envelope),
                envelopeSHA256: row.envelopeSHA256, updatedAt: row.updatedAt
            ))
            inlineBlobs.append(contentsOf: readable.filter { $0.plaintextBytes <= Int64(ProtocolV3.inlineBlobLimit) && $0.chunkCount == 1 })
        }
        markBlobsLocalUnavailable(missingBlobs)
        return (items, items.last?.seq, hasMore, inlineBlobs)
    }

    func recordHubSyncAccepted(_ accepted: [SyncAcceptedItem], pushedSeqByItemKey: [String: Int64], requiredBlobCountByItemKey: [String: Int]) throws {
        try writeQueue.sync {
            try transaction {
                let now = Self.timestamp(Date())
                for acc in accepted {
                    guard let syncKey = findSyncKeyByItemKeyUnlocked(acc.itemKey) else { continue }
                    let pushedSeq = pushedSeqByItemKey[acc.itemKey] ?? 0
                    let reqCount = requiredBlobCountByItemKey[acc.itemKey] ?? 0
                    let availSet = Set(acc.availableBlobIds)
                    let blobs = loadBlobsUnlocked(syncKey: syncKey, on: writeDB)
                    for b in blobs {
                        try setBlobCloudAvailableUnlocked(blobId: b.blobId, available: availSet.contains(b.blobId), now: now)
                    }
                    let allReqOnCloud = reqCount == 0 || blobs.filter { !$0.optional }.allSatisfy { availSet.contains($0.blobId) }
                    try exec("UPDATE sync_items SET hub_rev=?, updated_at=? WHERE sync_key=?;", [.int64(acc.hubRev), .text(now), .text(syncKey)])
                    try upsertTargetFactUnlocked(
                        syncKey: syncKey, targetId: "hub",
                        confirmedContent: allReqOnCloud ? "complete" : "metadata",
                        pushedLocalSeq: pushedSeq, remoteSeq: acc.seq,
                        pendingCompleteAck: false, lastError: nil, now: now
                    )
                }
            }
        }
    }

    func recordHubSyncRejected(_ rejected: [SyncRejectedItem]) {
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
    func recordTargetAcks(targetId: String, acks: [LANAckEntry], pushedSeqByItemKey: [String: Int64] = [:]) throws -> [String] {
        try writeQueue.sync {
            var completedSyncKeys: [String] = []
            try transaction {
                let now = Self.timestamp(Date())
                for ack in acks {
                    guard let syncKey = findSyncKeyByItemKeyUnlocked(ack.itemKey) else { continue }
                    if ack.confirmedContent == "complete" { completedSyncKeys.append(syncKey) }
                    var pushedSeq = pushedSeqByItemKey[ack.itemKey] ?? 0
                    if pushedSeq == 0 && ack.confirmedContent == "complete" {
                        pushedSeq = loadSyncItemLocalSeqUnlocked(syncKey: syncKey)
                    }
                    try upsertTargetFactUnlocked(
                        syncKey: syncKey, targetId: targetId,
                        confirmedContent: ack.confirmedContent, pushedLocalSeq: pushedSeq,
                        remoteSeq: 0, pendingCompleteAck: false, lastError: nil, now: now
                    )
                }
            }
            return completedSyncKeys
        }
    }

    func pendingCompleteAcks(targetId: String) -> [LANAckEntry] {
        readQueue.sync {
            query("""
            SELECT si.item_key FROM sync_item_targets t
            JOIN sync_items si ON si.sync_key=t.sync_key
            WHERE t.target_id=? AND t.pending_complete_ack=1 AND si.item_key IS NOT NULL;
            """, [.text(targetId)], on: readDB) { LANAckEntry(itemKey: $0.text(0), confirmedContent: "complete") }
        }
    }

    func clearPendingCompleteAcks(targetId: String, itemKeys: [String]) {
        writeQueue.sync {
            try? transaction {
                for ik in itemKeys {
                    if let sk = findSyncKeyByItemKeyUnlocked(ik) {
                        try exec("UPDATE sync_item_targets SET pending_complete_ack=0 WHERE sync_key=? AND target_id=?;", [.text(sk), .text(targetId)])
                    }
                }
            }
        }
    }

    /// 入站加密快照批量合并（同时服务 Hub pull / Hub conflict / Hub WS / LAN sync）。
    func applyInboundWireItems(
        _ wireItems: [WireSyncItem],
        sourceTargetId: String,
        keys: DerivedKeys,
        inlineBlobPayloads: [String: Data] = [:],
        autoDownloadMaxBytes: Int64 = 100 * 1_024 * 1_024
    ) throws -> InboundSyncApplyOutcome {
        var inlineIcons = Set<String>()
        let outcome = try writeQueue.sync { () throws -> InboundSyncApplyOutcome in
            var committedItems: [ClipboardItem] = []
            var acks: [LANAckEntry] = []
            var changedAny = false
            var needRepushAny = false
            var decryptionFailedAny = false
            var updatedSpaceName: String?
            var peersChanged = false

            try transaction {
                let now = Self.timestamp(Date())
                let isHub = sourceTargetId == "hub"
                var pendingMembers: [(seq: Int64, member: SignedMemberRecord)] = []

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
                            envelope: envData, encKey: keys.encKey,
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

                    if wire.entityKind == "member" {
                        guard !wire.deleted, wire.protected,
                              let remote = try? JSONDecoder.protocolV3.decode(MemberSnapshotPayload.self, from: decrypted),
                              remote.isPresent,
                              remote.syncKey.lowercased() == SyncCrypto.memberSyncKey(
                                  spaceId: keys.spaceId,
                                  targetDeviceId: remote.member.deviceId,
                                  approverDeviceId: remote.member.approverDeviceId
                              ),
                              SyncCrypto.itemKey(syncKey: remote.syncKey, itemKeySecret: keys.itemKeySecret) == wire.itemKey else {
                            decryptionFailedAny = true
                            continue
                        }
                        try observeLamportUnlocked(remote.versions.maxSeq)
                        if isHub && wire.hubRev > 0 {
                            // 若本机持有同 sync_key 的成员背书（如撤销后恢复重签导致 Hub CAS 冲突），同步推进 hub_rev 避免死循环
                            try exec(
                                "UPDATE sync_items SET hub_rev=MAX(hub_rev,?), updated_at=? WHERE sync_key=? AND entity_kind='member';",
                                [.int64(wire.hubRev), .text(now), .text(remote.syncKey)]
                            )
                        }
                        pendingMembers.append((wire.seq, remote.member))
                        acks.append(.init(itemKey: wire.itemKey, confirmedContent: "complete"))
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
                            remote: remote, cleanName: cleanName, wire: wire, envData: envData, sourceTargetId: sourceTargetId, now: now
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
                        let (changed, repush) = try applyInboundGroupUnlocked(
                            remote: remote, wire: wire, envData: envData, sourceTargetId: sourceTargetId, now: now
                        )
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
                        remote: remote, wire: wire, envData: envData, sourceTargetId: sourceTargetId,
                        isHub: isHub, keys: keys, inlineBlobPayloads: inlineBlobPayloads,
                        inlineIcons: &inlineIcons, autoDownloadMaxBytes: autoDownloadMaxBytes, now: now
                    )
                    if changed { changedAny = true }
                    if repush { needRepushAny = true }
                    if let liveItem { committedItems.append(liveItem) }
                    acks.append(.init(itemKey: wire.itemKey, confirmedContent: confirmed))
                }

                // 按 seq 升序做轻量不动点合并，避免 Hub/LAN 倒序拉取导致同批多跳背书链（A→B→C→D）漏加成员
                if !pendingMembers.isEmpty {
                    var remaining = pendingMembers.sorted { $0.seq < $1.seq }.map(\.member)
                    while !remaining.isEmpty {
                        var next: [SignedMemberRecord] = []
                        var progressed = false
                        for m in remaining {
                            if (try verifyAndApplySignedMemberUnlocked(m, allowOverwriteDifferentPin: false)) != nil {
                                changedAny = true
                                peersChanged = true
                                progressed = true
                            } else {
                                next.append(m)
                            }
                        }
                        if !progressed { break }
                        remaining = next
                    }
                }
            }
            if changedAny { cleanupOrphanedManagedFilesUnlocked() }
            return InboundSyncApplyOutcome(
                committedItems: committedItems, acks: acks,
                changedAny: changedAny, needRepushAny: needRepushAny,
                decryptionFailedAny: decryptionFailedAny, updatedSpaceName: updatedSpaceName,
                peersChanged: peersChanged
            )
        }
        // 局域网随卡片带来的图标不经过下载队列，提交后按哈希去重取色。
        if !inlineIcons.isEmpty {
            SourceIconFiles.refreshAccents(db: self, hashes: Array(inlineIcons))
            for hash in inlineIcons {
                SourceIconFiles.notifyPublished(dataDir.appendingPathComponent("app-icons/\(hash).png"))
            }
        }
        if outcome.peersChanged {
            _ = try? ensureLocalMemberAttestations(keys: keys)
        }
        return outcome
    }

    private func upsertInboundSimpleEntityUnlocked(
        syncKey: String,
        entityKind: String,
        itemId: String?,
        isPresent: Bool,
        mergedContentVer: CRDTVersion,
        mergedPresenceVer: CRDTVersion,
        localSeq: Int64,
        needsReseal: Bool,
        needRepush: Bool,
        wire: WireSyncItem,
        envData: Data,
        sourceTargetId: String,
        now: String
    ) throws {
        let isHub = sourceTargetId == "hub"
        try exec("""
        INSERT INTO sync_items(
            sync_key,entity_kind,item_id,item_key,origin,is_present,is_sensitive,is_protected,
            content_ver_seq,content_ver_device,presence_ver_seq,presence_ver_device,
            local_seq,hub_rev,payload_updated_at_ms,prep_state,prep_error,history_backfill,sync_eligible,updated_at
        ) VALUES(?,?,?,?,'remote',?,0,1,?,?,?,?,?,?,?, ?,NULL,0,1,?)
        ON CONFLICT(sync_key) DO UPDATE SET
            item_id=excluded.item_id, item_key=excluded.item_key, is_present=excluded.is_present,
            content_ver_seq=excluded.content_ver_seq, content_ver_device=excluded.content_ver_device,
            presence_ver_seq=excluded.presence_ver_seq, presence_ver_device=excluded.presence_ver_device,
            local_seq=MAX(sync_items.local_seq, excluded.local_seq),
            hub_rev=CASE WHEN ?=1 THEN excluded.hub_rev ELSE sync_items.hub_rev END,
            prep_state=excluded.prep_state, prep_error=NULL, updated_at=excluded.updated_at;
        """, [
            .text(syncKey), .text(entityKind), .opt(itemId), .text(wire.itemKey), .bool(isPresent),
            .int64(mergedContentVer.seq), .text(mergedContentVer.deviceId),
            .int64(mergedPresenceVer.seq), .text(mergedPresenceVer.deviceId),
            .int64(localSeq), .int64(isHub ? wire.hubRev : 0), .int64(Self.nowMs()),
            .text(needsReseal ? "pending_state" : "ready"), .text(now), .bool(isHub)
        ])
        if !needRepush {
            try upsertSyncItemPayloadUnlocked(
                syncKey: syncKey, keyEpoch: wire.keyEpoch, deleted: wire.deleted, protected: wire.protected,
                envelope: envData, envelopeSHA256: wire.envelopeSHA256, now: now
            )
        }
        try upsertTargetFactUnlocked(
            syncKey: syncKey, targetId: sourceTargetId,
            confirmedContent: "complete", pushedLocalSeq: needRepush ? 0 : localSeq,
            remoteSeq: wire.seq, pendingCompleteAck: false, lastError: nil, now: now
        )
    }

    private func applyInboundSpaceUnlocked(
        remote: SpaceSnapshotPayload,
        cleanName: String,
        wire: WireSyncItem,
        envData: Data,
        sourceTargetId: String,
        now: String
    ) throws -> (appliedName: String?, changed: Bool, needRepush: Bool) {
        let localVer = loadSimpleEntityVersionsUnlocked(syncKey: remote.syncKey, entityKind: "space")
        let localContentVer = localVer?.versions.content ?? .init()
        let localPresenceVer = localVer?.versions.presence ?? .init()
        let currentState = try readSyncStateUnlocked()

        let remoteWins: Bool
        if localVer == nil || remote.versions.content > localContentVer {
            remoteWins = true
        } else if localContentVer > remote.versions.content {
            remoteWins = false
        } else {
            // 精确平局按 UTF-8 字典序可交换收敛
            remoteWins = currentState.spaceName.utf8.lexicographicallyPrecedes(cleanName.utf8) || currentState.spaceName == cleanName
        }

        let mergedContentVer = max(localContentVer, remote.versions.content)
        let mergedPresenceVer = max(localPresenceVer, remote.versions.presence)
        let needRepush = (localVer != nil) && (!remoteWins || mergedContentVer > remote.versions.content || mergedPresenceVer > remote.versions.presence)
        let localChanged = (localVer == nil) || (remoteWins && currentState.spaceName != cleanName) || mergedContentVer > localContentVer || mergedPresenceVer > localPresenceVer
        let needsReseal = needRepush && !(!localChanged && hasReadyLocalPayloadUnlocked(syncKey: remote.syncKey, keyEpoch: wire.keyEpoch))
        let localSeq = needsReseal ? (try nextLocalSeqUnlocked()) : (localVer?.localSeq ?? 0)

        var appliedName: String? = nil
        var changed = false
        if remoteWins && currentState.spaceName != cleanName {
            try exec("UPDATE sync_state SET space_name=?, updated_at=? WHERE singleton_id=1;", [.text(cleanName), .text(now)])
            appliedName = cleanName
            changed = true
        }

        try upsertInboundSimpleEntityUnlocked(
            syncKey: remote.syncKey, entityKind: "space", itemId: remote.space.spaceId.lowercased(), isPresent: true,
            mergedContentVer: mergedContentVer, mergedPresenceVer: mergedPresenceVer,
            localSeq: localSeq, needsReseal: needsReseal, needRepush: needRepush,
            wire: wire, envData: envData, sourceTargetId: sourceTargetId, now: now
        )
        return (appliedName, changed, needRepush)
    }

    private func applyInboundGroupUnlocked(
        remote: GroupSnapshotPayload,
        wire: WireSyncItem,
        envData: Data,
        sourceTargetId: String,
        now: String
    ) throws -> (changed: Bool, needRepush: Bool) {
        let localVer = loadSimpleEntityVersionsUnlocked(syncKey: remote.syncKey, entityKind: "group")
        let (mergedPresent, mergedPresenceVer) = CRDTMerge.mergePresence(
            localPresent: localVer?.isPresent ?? false, localVer: localVer?.versions.presence ?? .init(),
            remotePresent: remote.isPresent, remoteVer: remote.versions.presence
        )
        let remoteContentWins = remote.versions.content >= (localVer?.versions.content ?? .init())
        let mergedContentVer = max(localVer?.versions.content ?? .init(), remote.versions.content)
        let needRepush = (localVer != nil) && (mergedPresent != remote.isPresent || mergedPresenceVer > remote.versions.presence || mergedContentVer > remote.versions.content)
        let localChanged = (localVer == nil) || mergedPresent != (localVer?.isPresent ?? false) || mergedPresenceVer > (localVer?.versions.presence ?? .init()) || mergedContentVer > (localVer?.versions.content ?? .init())
        let needsReseal = needRepush && !(!localChanged && hasReadyLocalPayloadUnlocked(syncKey: remote.syncKey, keyEpoch: wire.keyEpoch))
        let localSeq = needsReseal ? (try nextLocalSeqUnlocked()) : (localVer?.localSeq ?? 0)

        if !mergedPresent {
            try exec("UPDATE clipboard_items SET group_id=NULL WHERE group_id=?;", [.text(remote.syncKey)])
            try exec("DELETE FROM clipboard_groups WHERE id=?;", [.text(remote.syncKey)])
        } else if remoteContentWins, let g = remote.group {
            try exec("""
            INSERT INTO clipboard_groups(id,name,icon,is_hidden,sort_order,created_at,updated_at)
            VALUES(?,?,?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET name=excluded.name,icon=excluded.icon,
                is_hidden=excluded.is_hidden,sort_order=excluded.sort_order,updated_at=excluded.updated_at;
            """, [.text(g.id), .text(g.name), .text(g.icon), .bool(g.isHidden), .int(g.sortOrder), .text(g.createdAt), .text(g.updatedAt)])
        }

        try upsertInboundSimpleEntityUnlocked(
            syncKey: remote.syncKey, entityKind: "group", itemId: mergedPresent ? remote.syncKey : nil, isPresent: mergedPresent,
            mergedContentVer: mergedContentVer, mergedPresenceVer: mergedPresenceVer,
            localSeq: localSeq, needsReseal: needsReseal, needRepush: needRepush,
            wire: wire, envData: envData, sourceTargetId: sourceTargetId, now: now
        )
        return (true, needRepush)
    }

    private func applyInboundItemUnlocked(
        remote: ItemSnapshotPayload,
        wire: WireSyncItem,
        envData: Data,
        sourceTargetId: String,
        isHub: Bool,
        keys: DerivedKeys,
        inlineBlobPayloads: [String: Data],
        inlineIcons: inout Set<String>,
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
                try exec("UPDATE sync_items SET hub_rev=?, updated_at=? WHERE sync_key=?;", [.int64(wire.hubRev), .text(now), .text(remote.syncKey)])
            }
            try upsertTargetFactUnlocked(
                syncKey: remote.syncKey, targetId: sourceTargetId,
                confirmedContent: "complete", pushedLocalSeq: loadSyncItemLocalSeqUnlocked(syncKey: remote.syncKey),
                remoteSeq: wire.seq, pendingCompleteAck: false, lastError: nil, now: now
            )
            return (nil, "complete", false, false)
        }
        let merged = localSnap.map { CRDTMerge.mergeItemSnapshots(local: $0, remote: remote) } ?? remote
        let needRepush = localSnap != nil && Self.snapshotNeedsRepush(merged: merged, remote: remote)
        let localChanged = localSnap.map { Self.snapshotNeedsRepush(merged: merged, remote: $0) } ?? true
        let needsReseal = needRepush && !(!localChanged && hasReadyLocalPayloadUnlocked(syncKey: remote.syncKey, keyEpoch: keys.keyEpoch))
        let nextLocalSeq = needsReseal ? (try nextLocalSeqUnlocked()) : loadSyncItemLocalSeqUnlocked(syncKey: remote.syncKey)

        var liveItem: ClipboardItem? = nil
        var allRequiredLocal = true
        var needsBlobPull = false
        let availSet = Set(wire.availableBlobIds)

        if !merged.isPresent {
            try exec("DELETE FROM clipboard_items WHERE sync_key=?;", [.text(remote.syncKey)])
        } else if let body = merged.item {
            if let app = body.sourceApp {
                try exec("""
                INSERT INTO clipboard_apps(id,name,icon_hash,accent_start,accent_end,platform,created_at,updated_at)
                VALUES(?,?,?,?,?,?,?,?)
                ON CONFLICT(id) DO UPDATE SET name=excluded.name,
                    icon_hash=COALESCE(excluded.icon_hash,clipboard_apps.icon_hash),
                    -- 同一图标保留本机重算的颜色，避免旧快照覆盖。
                    accent_start=CASE WHEN clipboard_apps.icon_hash IS NOT NULL AND
                        (excluded.icon_hash IS NULL OR excluded.icon_hash=clipboard_apps.icon_hash)
                        THEN COALESCE(NULLIF(clipboard_apps.accent_start,''),excluded.accent_start) ELSE excluded.accent_start END,
                    accent_end=CASE WHEN clipboard_apps.icon_hash IS NOT NULL AND
                        (excluded.icon_hash IS NULL OR excluded.icon_hash=clipboard_apps.icon_hash)
                        THEN COALESCE(NULLIF(clipboard_apps.accent_end,''),excluded.accent_end) ELSE excluded.accent_end END,
                    platform=excluded.platform, updated_at=excluded.updated_at;
                """, [
                    .text(app.id), .text(app.name), .opt(app.iconHash),
                    .text(app.accentStart), .text(app.accentEnd), .text(app.platform),
                    .text(now), .text(now)
                ])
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

            let existingBlobs = Dictionary(uniqueKeysWithValues: loadBlobsUnlocked(syncKey: remote.syncKey, on: writeDB).map { ($0.blobId, $0) })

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
                            let url = dataDir.appendingPathComponent("app-icons/\(desc.plaintextSHA256).png")
                            if (try? plain.write(to: url, options: .atomic)) != nil {
                                inlineIcons.insert(desc.plaintextSHA256)
                                localReady = true
                            }
                        } else if desc.role == "image" {
                            let rel = "images/\(desc.plaintextSHA256).png"
                            try? plain.write(to: dataDir.appendingPathComponent(rel), options: .atomic)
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
                    if availSet.contains(desc.blobId),
                       (desc.role == "image" || (autoDownloadMaxBytes > 0 && desc.plaintextBytes <= autoDownloadMaxBytes)) {
                        needsBlobPull = true
                    }
                }
            }

            let existingRow = try queryOneThrowing(
                "SELECT id,content,thumbnail_file,remote_file_state FROM clipboard_items WHERE sync_key=? LIMIT 1;",
                [.text(remote.syncKey)], on: writeDB
            ) { (id: $0.text(0), content: $0.text(1), thumb: $0.optText(2), remoteState: $0.optText(3)) }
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

            try exec("""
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
            """, [
                .text(rowId), .text(remote.syncKey), .text(body.kind),
                .opt(safeSubKind?.rawValue), .opt(body.groupId), .opt(body.sourceApp?.id),
                .text(SyncCrypto.uuidV7()), .text(body.contentDeviceId), .text(body.contentDeviceName),
                .text(body.updatedByDeviceId), .text(resolvedContent), .opt(rich),
                .text(body.contentHash), .null, .text(body.summary), .int(max(0, body.textCharCount)),
                .opt(body.searchText), .opt(body.fileTypes), .int64(max(0, body.sizeBytes)),
                .opt(resolvedWidth), .opt(resolvedHeight), .opt(resolvedThumb), .int(max(0, body.useCount)),
                .bool(body.isFavorite), .bool(body.isPinned), .bool(body.isSensitive),
                .opt(body.note), .opt(resolvedRemoteState), .text(body.platform),
                .text(body.createdAt), .text(body.updatedAt), .text(body.metaUpdatedAt)
            ])
            liveItem = loadItemBySyncKeyUnlocked(syncKey: remote.syncKey)
        }

        let isProt = merged.isPresent && ((merged.item?.isPinned ?? false) || (merged.item?.isFavorite ?? false))
        let isSens = merged.item?.isSensitive ?? false
        let localState = allRequiredLocal ? (merged.item?.kind == "files" && localSnap != nil ? "external" : "managed") : "metadata"
        let liveRowId: String? = merged.isPresent ? liveItem?.id : nil

        try exec("""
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
            prep_state=excluded.prep_state, prep_error=NULL,
            local_state=CASE WHEN sync_items.local_state IN ('managed','external') AND excluded.local_state='metadata' THEN sync_items.local_state ELSE excluded.local_state END,
            needs_blob_pull=CASE WHEN excluded.is_present=0 OR sync_items.local_state IN ('managed','external') OR excluded.local_state IN ('managed','external') THEN 0 ELSE MAX(sync_items.needs_blob_pull, excluded.needs_blob_pull) END,
            updated_at=excluded.updated_at;
        """, [
            .text(remote.syncKey), .opt(liveRowId), .text(wire.itemKey),
            .bool(merged.isPresent), .bool(isSens), .bool(isProt),
            .int64(merged.versions.content.seq), .text(merged.versions.content.deviceId),
            .int64(merged.versions.presence.seq), .text(merged.versions.presence.deviceId),
            .int64(merged.versions.favorite.seq), .text(merged.versions.favorite.deviceId),
            .int64(merged.versions.pinned.seq), .text(merged.versions.pinned.deviceId),
            .int64(merged.versions.note.seq), .text(merged.versions.note.deviceId),
            .int64(merged.versions.groupRef.seq), .text(merged.versions.groupRef.deviceId),
            .int64(merged.versions.sensitive.seq), .text(merged.versions.sensitive.deviceId),
            .int64(nextLocalSeq), .int64(isHub ? wire.hubRev : 0), .int64(Self.nowMs()),
            .text(needsReseal ? "pending_state" : "ready"), .text(localState),
            .bool(needsBlobPull), .text(now), .bool(isHub)
        ])

        if !needRepush {
            try upsertSyncItemPayloadUnlocked(
                syncKey: remote.syncKey, keyEpoch: wire.keyEpoch, deleted: wire.deleted, protected: wire.protected,
                envelope: envData, envelopeSHA256: wire.envelopeSHA256, now: now
            )
        }

        if merged.isPresent {
            let existingBlobs = Dictionary(uniqueKeysWithValues: loadBlobsUnlocked(syncKey: remote.syncKey, on: writeDB).map { ($0.blobId, $0) })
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
                try upsertSyncBlobUnlocked(
                    StoredSyncBlob(
                        syncKey: remote.syncKey, blobId: desc.blobId, role: desc.role, optional: desc.optional,
                        plaintextSHA256: desc.plaintextSHA256, chunkHashes: prev?.chunkHashes ?? [],
                        plaintextBytes: desc.plaintextBytes, ciphertextBytes: desc.ciphertextBytes,
                        chunkSize: desc.chunkSize, chunkCount: desc.chunkCount, isZip: desc.isZip,
                        fileName: desc.fileName, localPath: localPath,
                        cloudAvailable: isHub ? availSet.contains(desc.blobId) : false, localAvailable: localReady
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
            return localSnap.blobs.first(where: { !$0.optional })?.blobId != merged.blobs.first(where: { !$0.optional })?.blobId
        }()

        let confirmedForSource: String
        if !merged.isPresent || merged.blobs.filter({ !$0.optional }).isEmpty {
            confirmedForSource = "complete"
        } else if isHub {
            confirmedForSource = merged.blobs.filter { !$0.optional }.allSatisfy { availSet.contains($0.blobId) } ? "complete" : "metadata"
        } else {
            let peerHasAllReq = merged.blobs.filter { !$0.optional }.allSatisfy { availSet.contains($0.blobId) }
            let alreadyConfirmedComplete = !peerHasAllReq && !contentActuallyChanged && (
                queryOne("SELECT confirmed_content FROM sync_item_targets WHERE sync_key=? AND target_id=? LIMIT 1;", [.text(remote.syncKey), .text(sourceTargetId)], on: writeDB) { $0.text(0) == "complete" } ?? false
            )
            confirmedForSource = (peerHasAllReq || alreadyConfirmedComplete) ? "complete" : "metadata"
        }

        try upsertTargetFactUnlocked(
            syncKey: remote.syncKey, targetId: sourceTargetId,
            confirmedContent: confirmedForSource, pushedLocalSeq: needRepush ? 0 : nextLocalSeq,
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
