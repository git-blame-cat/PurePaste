import Foundation
import SQLite3

// MARK: - Blob 任务队列、可选图标隔离与 404 原子降级

extension Database {
    public func pendingHubBlobUploads(maxAutoUploadBytes: Int64 = 0, limit: Int = 8) -> [PendingBlobWork] {
        readQueue.sync {
            var out: [PendingBlobWork] = []
            withStatement("""
            SELECT si.sync_key, si.item_key, si.origin, si.cloud_blob_policy, si.local_state,
                   b.blob_id, b.role, b.optional, sb.plaintext_sha256, sb.chunk_hashes_json,
                   sb.plaintext_bytes, sb.ciphertext_bytes, sb.chunk_size, sb.chunk_count,
                   b.is_zip, b.file_name, b.local_path, sb.cloud_available, b.local_available
            FROM sync_item_blobs b
            JOIN sync_blobs sb ON sb.blob_id=b.blob_id
            JOIN sync_items si ON si.sync_key=b.sync_key
            WHERE si.is_present=1
              AND si.prep_state='ready'
              AND b.local_available=1
              AND sb.cloud_available=0
              AND b.local_path IS NOT NULL
              AND si.sync_eligible=1
              AND (
                b.optional=1
                OR si.cloud_blob_policy='requested'
                OR (b.role='image' AND sb.plaintext_bytes <= ?)
                OR (si.cloud_blob_policy='auto' AND ? > 0 AND sb.plaintext_bytes <= ?)
              )
              AND (si.is_sensitive=0 OR ?=1)
            GROUP BY b.blob_id
            ORDER BY CASE WHEN si.cloud_blob_policy='requested' THEN 0 ELSE 1 END ASC, b.optional ASC, sb.plaintext_bytes ASC
            LIMIT ?;
            """, on: readDB) { st in
                sqlite3_bind_int64(st, 1, Int64(ProtocolV3.inlineBlobLimit))
                sqlite3_bind_int64(st, 2, maxAutoUploadBytes)
                sqlite3_bind_int64(st, 3, maxAutoUploadBytes)
                sqlite3_bind_int(st, 4, syncSensitiveEnabled ? 1 : 0)
                sqlite3_bind_int64(st, 5, Int64(limit))
                while sqlite3_step(st) == SQLITE_ROW {
                    out.append(readPendingBlobWorkRow(st))
                }
            }
            return out
        }
    }

    /// 仅返回必选主内容 Blob 下载队列（与装饰性 source_icon 严格隔离）。
    public func pendingBlobDownloads(limit: Int = 8) -> [PendingBlobWork] {
        readQueue.sync {
            var out: [PendingBlobWork] = []
            withStatement("""
            SELECT si.sync_key, si.item_key, si.origin, si.cloud_blob_policy, si.local_state,
                   b.blob_id, b.role, b.optional, sb.plaintext_sha256, sb.chunk_hashes_json,
                   sb.plaintext_bytes, sb.ciphertext_bytes, sb.chunk_size, sb.chunk_count,
                   b.is_zip, b.file_name, b.local_path, sb.cloud_available, b.local_available
            FROM sync_item_blobs b
            JOIN sync_blobs sb ON sb.blob_id=b.blob_id
            JOIN sync_items si ON si.sync_key=b.sync_key
            WHERE si.is_present=1
              AND b.optional=0
              AND b.local_available=0
              AND si.needs_blob_pull=1
            ORDER BY sb.plaintext_bytes ASC
            LIMIT ?;
            """, on: readDB) { st in
                sqlite3_bind_int64(st, 1, Int64(limit))
                while sqlite3_step(st) == SQLITE_ROW {
                    out.append(readPendingBlobWorkRow(st))
                }
            }
            return out
        }
    }

    /// 独立可选来源图标补齐队列（按 blob_id 去重，仅后台尽力拉取，零权限修改主条目状态）。
    public func pendingOptionalIconDownloads(limit: Int = 8) -> [PendingBlobWork] {
        readQueue.sync {
            var out: [PendingBlobWork] = []
            withStatement("""
            SELECT si.sync_key, si.item_key, si.origin, si.cloud_blob_policy, si.local_state,
                   b.blob_id, b.role, b.optional, sb.plaintext_sha256, sb.chunk_hashes_json,
                   sb.plaintext_bytes, sb.ciphertext_bytes, sb.chunk_size, sb.chunk_count,
                   b.is_zip, b.file_name, b.local_path, sb.cloud_available, b.local_available
            FROM sync_item_blobs b
            JOIN sync_blobs sb ON sb.blob_id=b.blob_id
            JOIN sync_items si ON si.sync_key=b.sync_key
            WHERE si.is_present=1
              AND b.optional=1
              AND b.local_available=0
            GROUP BY b.blob_id
            ORDER BY sb.updated_at DESC
            LIMIT ?;
            """, on: readDB) { st in
                sqlite3_bind_int64(st, 1, Int64(limit))
                while sqlite3_step(st) == SQLITE_ROW {
                    out.append(readPendingBlobWorkRow(st))
                }
            }
            return out
        }
    }

    /// 查询已知持有该条目完整主 Blob 的 LAN peer ID 集合，避免盲目向无关对端打 404。
    public func completePeerIdsForItem(syncKey: String) -> Set<String> {
        readQueue.sync {
            var ids = Set<String>()
            withStatement("""
            SELECT target_id FROM sync_item_targets
            WHERE sync_key=? AND target_id LIKE 'peer:%' AND confirmed_content='complete';
            """, on: readDB) { st in
                bindText(st, 1, syncKey)
                while sqlite3_step(st) == SQLITE_ROW {
                    let tid = colText(st, 0)
                    if tid.hasPrefix("peer:") { ids.insert(String(tid.dropFirst(5))) }
                }
            }
            return ids
        }
    }

    public func blobById(_ blobId: String) -> StoredSyncBlob? {
        readQueue.sync {
            var out: StoredSyncBlob?
            withStatement("""
            SELECT b.sync_key,b.blob_id,b.role,b.optional,sb.plaintext_sha256,sb.chunk_hashes_json,
                   sb.plaintext_bytes,sb.ciphertext_bytes,sb.chunk_size,sb.chunk_count,b.is_zip,b.file_name,
                   b.local_path,sb.cloud_available,b.local_available
            FROM sync_item_blobs b
            JOIN sync_blobs sb ON sb.blob_id=b.blob_id
            WHERE b.blob_id=? AND b.local_available=1 LIMIT 1;
            """, on: readDB) { st in
                bindText(st, 1, blobId)
                if sqlite3_step(st) == SQLITE_ROW { out = readSyncBlobRow(st) }
            }
            return out
        }
    }

    public func blobsForSyncKey(_ syncKey: String) -> [StoredSyncBlob] {
        readQueue.sync { loadBlobsReadUnlocked(syncKey: syncKey) }
    }

    public func markBlobCloudAvailable(syncKey: String, blobId: String, available: Bool, error: String? = nil) {
        writeQueue.sync {
            let now = Self.timestamp(Date())
            try? transaction {
                try setBlobCloudAvailableUnlocked(blobId: blobId, available: available, now: now)
                if available {
                    var affectedSyncKeys: [String] = []
                    try withThrowingStatement(
                        "SELECT DISTINCT sync_key FROM sync_item_blobs WHERE blob_id=?;",
                        on: writeDB
                    ) { st in
                        bindText(st, 1, blobId)
                        while sqlite3_step(st) == SQLITE_ROW { affectedSyncKeys.append(colText(st, 0)) }
                    }
                    for sk in affectedSyncKeys {
                        let allReady = loadBlobsForSyncKeyUnlocked(syncKey: sk).filter { !$0.optional }.allSatisfy(\.cloudAvailable)
                        if allReady {
                            try withThrowingStatement(
                                "UPDATE sync_item_targets SET confirmed_content='complete', last_error=NULL, updated_at=? WHERE sync_key=? AND target_id='hub' AND confirmed_content<>'none';",
                                on: writeDB
                            ) { st in
                                bindText(st, 1, now); bindText(st, 2, sk); try requireDone(st)
                            }
                        }
                    }
                } else if let error, !error.isEmpty {
                    try upsertTargetErrorUnlocked(syncKey: syncKey, targetId: "hub", error: error, now: now)
                }
            }
        }
    }

    public func markBlobBlocked(syncKey: String, blobId: String, reason: String) {
        writeQueue.sync {
            let now = Self.timestamp(Date())
            try? transaction {
                try withThrowingStatement("UPDATE sync_items SET cloud_blob_policy='blocked', updated_at=? WHERE sync_key=?;", on: writeDB) { st in
                    bindText(st, 1, now); bindText(st, 2, syncKey); try requireDone(st)
                }
                try upsertTargetErrorUnlocked(syncKey: syncKey, targetId: "hub", error: reason, now: now)
            }
        }
    }

    /// 标记附件已落盘：严格区分可选 Blob（如 source_icon）与必选主 Blob，绝不因可选图标完成而误清主文件下载态；
    /// 必选主 Blob 全部落盘时返回最新卡片以便统一触发自动写回。
    @discardableResult
    public func markBlobLocalReady(
        syncKey: String,
        blobId: String,
        localPath: String,
        isOptional: Bool = false,
        contentOverride: String? = nil,
        fileTypesOverride: String? = nil,
        thumbnailFile: String? = nil,
        width: Int? = nil,
        height: Int? = nil,
        sourcePeerId: String? = nil
    ) -> ClipboardItem? {
        writeQueue.sync {
            let now = Self.timestamp(Date())
            var readyItem: ClipboardItem? = nil
            try? transaction {
                if isOptional {
                    // 可选共享 Blob（来源图标）一次落盘后同步标记全部共享条目，避免重复拉取且绝不影响主条目下载态
                    try withThrowingStatement(
                        "UPDATE sync_item_blobs SET local_path=?, local_available=1, updated_at=? WHERE blob_id=? AND optional=1;",
                        on: writeDB
                    ) { st in
                        bindText(st, 1, localPath); bindText(st, 2, now); bindText(st, 3, blobId)
                        try requireDone(st)
                    }
                    return
                }
                try withThrowingStatement(
                    "UPDATE sync_item_blobs SET local_path=?, local_available=1, updated_at=? WHERE sync_key=? AND blob_id=?;",
                    on: writeDB
                ) { st in
                    bindText(st, 1, localPath); bindText(st, 2, now); bindText(st, 3, syncKey); bindText(st, 4, blobId)
                    try requireDone(st)
                }

                let allRequiredReady = loadBlobsForSyncKeyUnlocked(syncKey: syncKey)
                    .filter { !$0.optional }
                    .allSatisfy(\.localAvailable)
                if allRequiredReady {
                    try withThrowingStatement(
                        "UPDATE sync_items SET local_state='managed', needs_blob_pull=0, updated_at=? WHERE sync_key=?;",
                        on: writeDB
                    ) { st in
                        bindText(st, 1, now); bindText(st, 2, syncKey); try requireDone(st)
                    }
                    if let contentOverride {
                        try withThrowingStatement("""
                        UPDATE clipboard_items SET content=?, file_types=COALESCE(?,file_types),
                            thumbnail_file=COALESCE(?,thumbnail_file), width=COALESCE(?,width),
                            height=COALESCE(?,height), remote_file_state=NULL
                        WHERE sync_key=?;
                        """, on: writeDB) { st in
                            bindText(st, 1, contentOverride); bindOptionalText(st, 2, fileTypesOverride)
                            bindOptionalText(st, 3, thumbnailFile); bindOptionalInt(st, 4, width)
                            bindOptionalInt(st, 5, height); bindText(st, 6, syncKey); try requireDone(st)
                        }
                    } else {
                        try withThrowingStatement("UPDATE clipboard_items SET remote_file_state=NULL WHERE sync_key=?;", on: writeDB) { st in
                            bindText(st, 1, syncKey); try requireDone(st)
                        }
                    }
                    if let sourcePeerId, !sourcePeerId.isEmpty {
                        try withThrowingStatement("""
                        INSERT INTO sync_item_targets(sync_key,target_id,confirmed_content,pushed_local_seq,remote_seq,pending_complete_ack,updated_at)
                        VALUES(?,?,'complete',0,0,1,?)
                        ON CONFLICT(sync_key,target_id) DO UPDATE SET
                            confirmed_content='complete', pending_complete_ack=1, last_error=NULL, updated_at=excluded.updated_at;
                        """, on: writeDB) { st in
                            bindText(st, 1, syncKey); bindText(st, 2, "peer:\(sourcePeerId)"); bindText(st, 3, now); try requireDone(st)
                        }
                    }
                    readyItem = loadItemBySyncKeyUnlocked(syncKey: syncKey)
                }
            }
            return readyItem
        }
    }

    /// 用户主动取消下载时清零 needs_blob_pull，避免后台队列立刻复活重下。
    public func clearNeedsBlobPull(syncKey: String) {
        let now = Self.timestamp(Date())
        try? writeQueue.sync {
            try withThrowingStatement("UPDATE sync_items SET needs_blob_pull=0, updated_at=? WHERE sync_key=?;", on: writeDB) { st in
                bindText(st, 1, now); bindText(st, 2, syncKey); try requireDone(st)
            }
        }
    }

    /// 用户主动取消云端上传时将 cloud_blob_policy 置为 canceled，避免下一轮后台泵立即重传。
    public func markCloudUploadCanceled(syncKey: String) {
        let now = Self.timestamp(Date())
        try? writeQueue.sync {
            try withThrowingStatement(
                "UPDATE sync_items SET cloud_blob_policy='canceled', updated_at=? WHERE sync_key=? AND cloud_blob_policy IN ('auto','requested');",
                on: writeDB
            ) { st in
                bindText(st, 1, now); bindText(st, 2, syncKey); try requireDone(st)
            }
        }
    }

    /// 404 自愈：装饰性可选图标仅清理云端可用态，绝不降级主条目；必选主 Blob 遇 404 立刻原子降级该源，
    /// 仅当无 Hub 或其他在线完整 LAN 源时清 needs_blob_pull=0 并置 remote_file_state='failed'。
    public func handleBlob404(
        syncKey: String,
        blobId: String,
        sourceTargetId: String,
        isOptional: Bool = false,
        onlinePeerIds: Set<String> = []
    ) {
        writeQueue.sync {
            let now = Self.timestamp(Date())
            try? transaction {
                if sourceTargetId == "hub" {
                    try setBlobCloudAvailableUnlocked(blobId: blobId, available: false, now: now)
                }
                if isOptional { return }
                try withThrowingStatement(
                    "UPDATE sync_item_targets SET confirmed_content='metadata', updated_at=? WHERE sync_key=? AND target_id=?;",
                    on: writeDB
                ) { st in
                    bindText(st, 1, now); bindText(st, 2, syncKey); bindText(st, 3, sourceTargetId); try requireDone(st)
                }
                var hasOtherAvailableSource = false
                try withThrowingStatement(
                    "SELECT target_id FROM sync_item_targets WHERE sync_key=? AND confirmed_content='complete';",
                    on: writeDB
                ) { st in
                    bindText(st, 1, syncKey)
                    while sqlite3_step(st) == SQLITE_ROW {
                        let tid = colText(st, 0)
                        if tid == "hub" {
                            // Hub 必须该 blob 仍 cloud_available=1 才算可用
                            var hubHas = false
                            withStatement("SELECT cloud_available FROM sync_blobs WHERE blob_id=?;", on: writeDB) { bst in
                                bindText(bst, 1, blobId)
                                if sqlite3_step(bst) == SQLITE_ROW { hubHas = sqlite3_column_int(bst, 0) != 0 }
                            }
                            if hubHas { hasOtherAvailableSource = true; break }
                        } else if tid.hasPrefix("peer:") {
                            let pid = String(tid.dropFirst(5))
                            if onlinePeerIds.contains(pid) { hasOtherAvailableSource = true; break }
                        }
                    }
                }
                if !hasOtherAvailableSource {
                    try withThrowingStatement("UPDATE sync_items SET needs_blob_pull=0, updated_at=? WHERE sync_key=?;", on: writeDB) { st in
                        bindText(st, 1, now); bindText(st, 2, syncKey); try requireDone(st)
                    }
                    try withThrowingStatement("UPDATE clipboard_items SET remote_file_state='failed' WHERE sync_key=? AND remote_file_state IS NOT NULL;", on: writeDB) { st in
                        bindText(st, 1, syncKey); try requireDone(st)
                    }
                }
            }
        }
    }

    public func requestManualAction(syncKey: String, channel: String, action: SyncChannelAction) {
        writeQueue.sync {
            let now = Self.timestamp(Date())
            try? transaction {
                // 读取当前条目状态：单通道操作绝不无条件推进共享 local_seq 或将已 ready 状态退回 pending_state
                var isUnfinalizedDraft = false
                var curLocalSeq: Int64 = 0
                var curPrepState = "ready"
                var curSyncEligible = true
                var found = false
                try withThrowingStatement("""
                SELECT CASE WHEN si.prep_state='pending_content' OR (si.item_key IS NULL AND i.kind='files' AND NOT EXISTS(SELECT 1 FROM sync_item_blobs b WHERE b.sync_key=si.sync_key AND b.optional=0)) THEN 1 ELSE 0 END,
                       si.local_seq, si.prep_state, si.sync_eligible
                FROM sync_items si LEFT JOIN clipboard_items i ON i.sync_key=si.sync_key
                WHERE si.sync_key=? LIMIT 1;
                """, on: writeDB) { st in
                    bindText(st, 1, syncKey)
                    if sqlite3_step(st) == SQLITE_ROW {
                        found = true
                        isUnfinalizedDraft = sqlite3_column_int(st, 0) != 0
                        curLocalSeq = sqlite3_column_int64(st, 1)
                        curPrepState = colText(st, 2)
                        curSyncEligible = sqlite3_column_int(st, 3) != 0
                    }
                }
                guard found else { return }
                let needsReseal = !isUnfinalizedDraft && (curPrepState == "failed" || !curSyncEligible)
                let nextPrep = isUnfinalizedDraft ? "pending_content" : (needsReseal ? "pending_state" : curPrepState)

                switch action {
                case .upload:
                    let effectiveSeq = curLocalSeq > 0 ? curLocalSeq : (try nextLocalSeqUnlocked())
                    if channel == "hub" {
                        try withThrowingStatement("""
                        UPDATE sync_items SET
                            cloud_blob_policy='requested', sync_eligible=1, local_seq=?,
                            prep_state=?, prep_error=NULL, updated_at=?
                        WHERE sync_key=?;
                        """, on: writeDB) { st in
                            sqlite3_bind_int64(st, 1, effectiveSeq); bindText(st, 2, nextPrep)
                            bindText(st, 3, now); bindText(st, 4, syncKey); try requireDone(st)
                        }
                        // 仅重置 hub 通道自身（若尚未推过元数据或此前报错才清 pushed_local_seq），绝不污染 LAN 绿标
                        try withThrowingStatement("""
                        INSERT INTO sync_item_targets(sync_key,target_id,confirmed_content,pushed_local_seq,remote_seq,pending_complete_ack,last_error,attempts,next_retry_at,updated_at)
                        VALUES(?,'hub','none',0,0,0,NULL,0,NULL,?)
                        ON CONFLICT(sync_key,target_id) DO UPDATE SET
                            pushed_local_seq=CASE WHEN ? = 1 OR confirmed_content='none' OR last_error IS NOT NULL THEN 0 ELSE pushed_local_seq END,
                            last_error=NULL, next_retry_at=NULL, attempts=0, updated_at=excluded.updated_at;
                        """, on: writeDB) { st in
                            bindText(st, 1, syncKey); bindText(st, 2, now)
                            sqlite3_bind_int(st, 3, needsReseal ? 1 : 0); try requireDone(st)
                        }
                    } else {
                        try withThrowingStatement("""
                        UPDATE sync_items SET
                            sync_eligible=1, local_seq=?,
                            prep_state=?, prep_error=NULL, updated_at=?
                        WHERE sync_key=?;
                        """, on: writeDB) { st in
                            sqlite3_bind_int64(st, 1, effectiveSeq); bindText(st, 2, nextPrep)
                            bindText(st, 3, now); bindText(st, 4, syncKey); try requireDone(st)
                        }
                        // 仅重置 peer:* 通道目标，绝不污染 Hub 绿标
                        try withThrowingStatement(
                            "UPDATE sync_item_targets SET pushed_local_seq=0, last_error=NULL, next_retry_at=NULL, attempts=0, updated_at=? WHERE sync_key=? AND target_id LIKE 'peer:%';",
                            on: writeDB
                        ) { st in
                            bindText(st, 1, now); bindText(st, 2, syncKey); try requireDone(st)
                        }
                    }
                case .download:
                    try withThrowingStatement("UPDATE sync_items SET needs_blob_pull=1, updated_at=? WHERE sync_key=?;", on: writeDB) { st in
                        bindText(st, 1, now); bindText(st, 2, syncKey); try requireDone(st)
                    }
                case .retry:
                    let effectiveSeq = curLocalSeq > 0 ? curLocalSeq : (try nextLocalSeqUnlocked())
                    if channel == "hub" {
                        try withThrowingStatement("""
                        UPDATE sync_items SET
                            local_seq=?, prep_state=?, prep_error=NULL,
                            cloud_blob_policy=CASE WHEN cloud_blob_policy='blocked' THEN 'requested' ELSE cloud_blob_policy END,
                            updated_at=?
                        WHERE sync_key=?;
                        """, on: writeDB) { st in
                            sqlite3_bind_int64(st, 1, effectiveSeq); bindText(st, 2, nextPrep)
                            bindText(st, 3, now); bindText(st, 4, syncKey); try requireDone(st)
                        }
                        try withThrowingStatement("""
                        INSERT INTO sync_item_targets(sync_key,target_id,confirmed_content,pushed_local_seq,remote_seq,pending_complete_ack,last_error,attempts,next_retry_at,updated_at)
                        VALUES(?,'hub','none',0,0,0,NULL,0,NULL,?)
                        ON CONFLICT(sync_key,target_id) DO UPDATE SET
                            pushed_local_seq=CASE WHEN ? = 1 OR confirmed_content='none' OR last_error IS NOT NULL THEN 0 ELSE pushed_local_seq END,
                            last_error=NULL, next_retry_at=NULL, attempts=0, updated_at=excluded.updated_at;
                        """, on: writeDB) { st in
                            bindText(st, 1, syncKey); bindText(st, 2, now)
                            sqlite3_bind_int(st, 3, needsReseal ? 1 : 0); try requireDone(st)
                        }
                    } else {
                        try withThrowingStatement("""
                        UPDATE sync_items SET
                            local_seq=?, prep_state=?, prep_error=NULL, updated_at=?
                        WHERE sync_key=?;
                        """, on: writeDB) { st in
                            sqlite3_bind_int64(st, 1, effectiveSeq); bindText(st, 2, nextPrep)
                            bindText(st, 3, now); bindText(st, 4, syncKey); try requireDone(st)
                        }
                        try withThrowingStatement(
                            "UPDATE sync_item_targets SET pushed_local_seq=0, last_error=NULL, next_retry_at=NULL, attempts=0, updated_at=? WHERE sync_key=? AND target_id LIKE 'peer:%';",
                            on: writeDB
                        ) { st in
                            bindText(st, 1, now); bindText(st, 2, syncKey); try requireDone(st)
                        }
                    }
                case .none:
                    break
                }
            }
        }
    }

    public func pendingDraftFileItems(limit: Int = 16) -> [ClipboardItem] {
        writeQueue.sync {
            var keys: [String] = []
            withStatement("""
            SELECT sync_key FROM sync_items
            WHERE entity_kind='item' AND is_present=1 AND prep_state='pending_content'
            ORDER BY local_seq ASC LIMIT ?;
            """, on: writeDB) { st in
                sqlite3_bind_int64(st, 1, Int64(limit))
                while sqlite3_step(st) == SQLITE_ROW { keys.append(colText(st, 0)) }
            }
            return keys.compactMap { loadItemBySyncKeyUnlocked(syncKey: $0) }
        }
    }

    public func markDraftPrepError(syncKey: String, error: String) {
        writeQueue.sync {
            let now = Self.timestamp(Date())
            try? markPrepErrorUnlocked(syncKey: syncKey, error: error, now: now)
        }
    }

    public func itemsNeedingImageBlobRegistration(limit: Int = 32) -> [ClipboardItem] {
        writeQueue.sync {
            var keys: [String] = []
            withStatement("""
            SELECT i.sync_key FROM clipboard_items i
            JOIN sync_items si ON si.sync_key=i.sync_key
            WHERE i.kind='image' AND si.is_present=1 AND si.origin='local'
              AND NOT EXISTS (SELECT 1 FROM sync_item_blobs b WHERE b.sync_key=i.sync_key AND b.optional=0)
            ORDER BY i.updated_at DESC LIMIT ?;
            """, on: writeDB) { st in
                sqlite3_bind_int64(st, 1, Int64(limit))
                while sqlite3_step(st) == SQLITE_ROW { keys.append(colText(st, 0)) }
            }
            return keys.compactMap { loadItemBySyncKeyUnlocked(syncKey: $0) }
        }
    }

    /// 查找尚未登记可选 source_icon Blob 的本机条目（供同步来源应用图标给 Windows / Android）。
    public func itemsNeedingSourceIconRegistration(limit: Int = 32) -> [(syncKey: String, iconHash: String)] {
        readQueue.sync {
            var out: [(String, String)] = []
            withStatement("""
            SELECT i.sync_key, a.icon_hash FROM clipboard_items i
            JOIN clipboard_apps a ON a.id=i.source_app_id
            JOIN sync_items si ON si.sync_key=i.sync_key
            WHERE si.is_present=1 AND si.origin='local' AND si.prep_state IN ('pending_state', 'ready')
              AND a.icon_hash IS NOT NULL AND a.icon_hash <> ''
              AND NOT EXISTS (SELECT 1 FROM sync_item_blobs b WHERE b.sync_key=i.sync_key AND b.role='source_icon')
            ORDER BY i.updated_at DESC LIMIT ?;
            """, on: readDB) { st in
                sqlite3_bind_int64(st, 1, Int64(limit))
                while sqlite3_step(st) == SQLITE_ROW {
                    out.append((colText(st, 0), colText(st, 1)))
                }
            }
            return out
        }
    }
}
