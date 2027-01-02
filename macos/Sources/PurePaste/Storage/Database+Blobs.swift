import Foundation
import SQLite3

// MARK: - Blob 任务队列、可选图标隔离与 404 原子降级

extension Database {
    private static let pendingBlobWorkSelect = """
    SELECT si.sync_key, si.item_key, si.origin, si.cloud_blob_policy, si.local_state,
           b.blob_id, b.role, b.optional, sb.plaintext_sha256, sb.chunk_hashes_json,
           sb.plaintext_bytes, sb.ciphertext_bytes, sb.chunk_size, sb.chunk_count,
           b.is_zip, b.file_name, b.local_path, sb.cloud_available, b.local_available
    FROM sync_item_blobs b
    JOIN sync_blobs sb ON sb.blob_id=b.blob_id
    JOIN sync_items si ON si.sync_key=b.sync_key
    """

    func pendingHubBlobUploads(maxAutoUploadBytes: Int64 = 0, limit: Int = 8) -> [PendingBlobWork] {
        readQueue.sync {
            query("""
            \(Self.pendingBlobWorkSelect)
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
            """, [
                .int(ProtocolV3.inlineBlobLimit),
                .int64(maxAutoUploadBytes), .int64(maxAutoUploadBytes),
                .bool(syncSensitiveEnabled), .int(limit)
            ], on: readDB, readPendingBlobWorkRow)
        }
    }

    /// 查询指定条目的主必选 Blob 任务信息（供下载保存框判断单文件/多文件 ZIP 与建议文件名）。
    func primaryRequiredBlobWork(syncKey: String) -> PendingBlobWork? {
        readQueue.sync {
            queryOne("""
            \(Self.pendingBlobWorkSelect)
            WHERE si.sync_key=? AND b.optional=0
            LIMIT 1;
            """, [.text(syncKey)], on: readDB, readPendingBlobWorkRow)
        }
    }

    /// 仅返回必选主内容 Blob 下载队列（与装饰性 source_icon 严格隔离）。
    func pendingBlobDownloads(limit: Int = 8) -> [PendingBlobWork] {
        readQueue.sync {
            query("""
            \(Self.pendingBlobWorkSelect)
            WHERE si.is_present=1
              AND b.optional=0
              AND b.local_available=0
              AND si.needs_blob_pull=1
            ORDER BY sb.plaintext_bytes ASC
            LIMIT ?;
            """, [.int(limit)], on: readDB, readPendingBlobWorkRow)
        }
    }

    /// 独立可选来源图标补齐队列（按 blob_id 去重，仅后台尽力拉取，零权限修改主条目状态）。
    func pendingOptionalIconDownloads(limit: Int = 8) -> [PendingBlobWork] {
        readQueue.sync {
            query("""
            \(Self.pendingBlobWorkSelect)
            WHERE si.is_present=1
              AND b.optional=1
              AND b.local_available=0
            GROUP BY b.blob_id
            ORDER BY sb.updated_at DESC
            LIMIT ?;
            """, [.int(limit)], on: readDB, readPendingBlobWorkRow)
        }
    }

    /// 查询已知持有该条目完整主 Blob 的 LAN peer ID 集合，避免盲目向无关对端打 404。
    func completePeerIdsForItem(syncKey: String) -> Set<String> {
        readQueue.sync {
            let rows = query(
                "SELECT target_id FROM sync_item_targets WHERE sync_key=? AND target_id LIKE 'peer:%' AND confirmed_content='complete';",
                [.text(syncKey)], on: readDB
            ) { $0.text(0) }
            return Set(rows.compactMap { $0.hasPrefix("peer:") ? String($0.dropFirst(5)) : nil })
        }
    }

    /// 核验标记 local_available=1 的 Blob 源文件是否仍可读（仅允许常规文件，防止已删外置文件虚报）。
    nonisolated static func isLocalBlobReadable(_ blob: StoredSyncBlob) -> Bool {
        guard blob.localAvailable, let path = blob.localPath, !path.isEmpty else { return false }
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && !isDir.boolValue
    }

    /// 惰性将磁盘已缺失的本地 Blob 降级为 local_available=0（仅更新 sync_item_blobs，不污染本机卡片状态）。
    func markBlobsLocalUnavailable(_ pairs: [(syncKey: String, blobId: String)]) {
        guard !pairs.isEmpty else { return }
        let now = Self.timestamp(Date())
        writeQueue.sync {
            try? transaction {
                for (syncKey, blobId) in pairs {
                    try exec(
                        "UPDATE sync_item_blobs SET local_available=0, updated_at=? WHERE sync_key=? AND blob_id=? AND local_available=1;",
                        [.text(now), .text(syncKey), .text(blobId)]
                    )
                }
            }
        }
    }

    func blobById(_ blobId: String) -> StoredSyncBlob? {
        readQueue.sync {
            queryOne("""
            SELECT b.sync_key,b.blob_id,b.role,b.optional,sb.plaintext_sha256,sb.chunk_hashes_json,
                   sb.plaintext_bytes,sb.ciphertext_bytes,sb.chunk_size,sb.chunk_count,b.is_zip,b.file_name,
                   b.local_path,sb.cloud_available,b.local_available
            FROM sync_item_blobs b
            JOIN sync_blobs sb ON sb.blob_id=b.blob_id
            WHERE b.blob_id=? AND b.local_available=1 LIMIT 1;
            """, [.text(blobId)], on: readDB, readSyncBlobRow)
        }
    }

    func blobsForSyncKey(_ syncKey: String) -> [StoredSyncBlob] {
        readQueue.sync { loadBlobsUnlocked(syncKey: syncKey, on: readDB) }
    }

    func markBlobCloudAvailable(syncKey: String, blobId: String, available: Bool, error: String? = nil) {
        writeQueue.sync {
            let now = Self.timestamp(Date())
            try? transaction {
                try setBlobCloudAvailableUnlocked(blobId: blobId, available: available, now: now)
                if available {
                    let affectedSyncKeys = try queryThrowing(
                        "SELECT DISTINCT sync_key FROM sync_item_blobs WHERE blob_id=?;",
                        [.text(blobId)], on: writeDB
                    ) { $0.text(0) }
                    for sk in affectedSyncKeys {
                        let allReady = loadBlobsUnlocked(syncKey: sk, on: writeDB).filter { !$0.optional }.allSatisfy(\.cloudAvailable)
                        if allReady {
                            try exec(
                                "UPDATE sync_item_targets SET confirmed_content='complete', last_error=NULL, updated_at=? WHERE sync_key=? AND target_id='hub' AND confirmed_content<>'none';",
                                [.text(now), .text(sk)]
                            )
                        }
                    }
                } else if let error, !error.isEmpty {
                    try upsertTargetErrorUnlocked(syncKey: syncKey, targetId: "hub", error: error, now: now)
                }
            }
        }
    }

    func markBlobBlocked(syncKey: String, blobId: String, reason: String) {
        writeQueue.sync {
            let now = Self.timestamp(Date())
            try? transaction {
                try exec("UPDATE sync_items SET cloud_blob_policy='blocked', updated_at=? WHERE sync_key=?;", [.text(now), .text(syncKey)])
                try upsertTargetErrorUnlocked(syncKey: syncKey, targetId: "hub", error: reason, now: now)
            }
        }
    }

    /// 标记附件已落盘：严格区分可选 Blob（如 source_icon）与必选主 Blob，绝不因可选图标完成而误清主文件下载态；
    /// 必选主 Blob 全部落盘时返回最新卡片以便统一触发自动写回。
    @discardableResult
    func markBlobLocalReady(
        syncKey: String,
        blobId: String,
        localPath: String,
        isOptional: Bool = false,
        contentOverride: String? = nil,
        fileTypesOverride: String? = nil,
        thumbnailFile: String? = nil,
        width: Int? = nil,
        height: Int? = nil,
        sourcePeerId: String? = nil,
        localState: String = "managed",
        markBlobLocalAvailable: Bool = true
    ) -> ClipboardItem? {
        writeQueue.sync {
            let now = Self.timestamp(Date())
            var readyItem: ClipboardItem? = nil
            try? transaction {
                if isOptional {
                    try exec(
                        "UPDATE sync_item_blobs SET local_path=?, local_available=1, updated_at=? WHERE blob_id=? AND optional=1;",
                        [.text(localPath), .text(now), .text(blobId)]
                    )
                    return
                }
                try exec(
                    "UPDATE sync_item_blobs SET local_path=?, local_available=?, updated_at=? WHERE sync_key=? AND blob_id=?;",
                    [.text(localPath), .bool(markBlobLocalAvailable), .text(now), .text(syncKey), .text(blobId)]
                )

                if localState != "external" {
                    let allRequiredReady = loadBlobsUnlocked(syncKey: syncKey, on: writeDB)
                        .filter { !$0.optional }
                        .allSatisfy(\.localAvailable)
                    guard allRequiredReady else { return }
                }

                try exec("UPDATE sync_items SET local_state=?, needs_blob_pull=0, updated_at=? WHERE sync_key=?;", [.text(localState), .text(now), .text(syncKey)])
                if let contentOverride {
                    try exec("""
                    UPDATE clipboard_items SET content=?, file_types=COALESCE(?,file_types),
                        thumbnail_file=COALESCE(?,thumbnail_file), width=COALESCE(?,width),
                        height=COALESCE(?,height), remote_file_state=NULL
                    WHERE sync_key=?;
                    """, [.text(contentOverride), .opt(fileTypesOverride), .opt(thumbnailFile), .opt(width), .opt(height), .text(syncKey)])
                } else {
                    try exec("UPDATE clipboard_items SET remote_file_state=NULL WHERE sync_key=?;", [.text(syncKey)])
                }
                if let sourcePeerId, !sourcePeerId.isEmpty {
                    try exec("""
                    INSERT INTO sync_item_targets(sync_key,target_id,confirmed_content,pushed_local_seq,remote_seq,pending_complete_ack,updated_at)
                    VALUES(?,?,'complete',0,0,1,?)
                    ON CONFLICT(sync_key,target_id) DO UPDATE SET
                        confirmed_content='complete', pending_complete_ack=1, last_error=NULL, updated_at=excluded.updated_at;
                    """, [.text(syncKey), .text("peer:\(sourcePeerId)"), .text(now)])
                }
                readyItem = loadItemBySyncKeyUnlocked(syncKey: syncKey)
            }
            return readyItem
        }
    }

    /// 外部保存文件被用户手动删除后自动降级为 external_missing 并恢复可重新下载态。
    func markExternalFileMissing(syncKey: String) {
        let now = Self.timestamp(Date())
        writeQueue.sync {
            try? transaction {
                try exec("UPDATE sync_items SET local_state='external_missing', needs_blob_pull=0, updated_at=? WHERE sync_key=?;", [.text(now), .text(syncKey)])
                try exec("UPDATE sync_item_blobs SET local_available=0, updated_at=? WHERE sync_key=? AND optional=0;", [.text(now), .text(syncKey)])
                try exec("UPDATE clipboard_items SET remote_file_state='available' WHERE sync_key=?;", [.text(syncKey)])
            }
        }
    }

    /// 用户主动取消下载时清零 needs_blob_pull，避免后台队列立刻复活重下。
    func clearNeedsBlobPull(syncKey: String) {
        let now = Self.timestamp(Date())
        writeQueue.sync {
            try? exec("UPDATE sync_items SET needs_blob_pull=0, updated_at=? WHERE sync_key=?;", [.text(now), .text(syncKey)])
        }
    }

    /// 用户主动取消云端上传时将 cloud_blob_policy 置为 canceled，避免下一轮后台泵立即重传。
    func markCloudUploadCanceled(syncKey: String) {
        let now = Self.timestamp(Date())
        writeQueue.sync {
            try? exec(
                "UPDATE sync_items SET cloud_blob_policy='canceled', updated_at=? WHERE sync_key=? AND cloud_blob_policy IN ('auto','requested');",
                [.text(now), .text(syncKey)]
            )
        }
    }

    /// 404 自愈：装饰性可选图标仅清理云端可用态，绝不降级主条目；必选主 Blob 遇 404 立刻原子降级该源，
    /// 仅当无 Hub 或其他在线完整 LAN 源时清 needs_blob_pull=0 并置 remote_file_state='failed'。
    func handleBlob404(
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
                try exec(
                    "UPDATE sync_item_targets SET confirmed_content='metadata', updated_at=? WHERE sync_key=? AND target_id=?;",
                    [.text(now), .text(syncKey), .text(sourceTargetId)]
                )
                let completeTargets = try queryThrowing(
                    "SELECT target_id FROM sync_item_targets WHERE sync_key=? AND confirmed_content='complete';",
                    [.text(syncKey)], on: writeDB
                ) { $0.text(0) }
                let hasOtherAvailableSource = completeTargets.contains { tid in
                    if tid == "hub" {
                        return queryOne("SELECT cloud_available FROM sync_blobs WHERE blob_id=?;", [.text(blobId)], on: writeDB) { $0.bool(0) } ?? false
                    }
                    return tid.hasPrefix("peer:") && onlinePeerIds.contains(String(tid.dropFirst(5)))
                }
                if !hasOtherAvailableSource {
                    try exec("UPDATE sync_items SET needs_blob_pull=0, updated_at=? WHERE sync_key=?;", [.text(now), .text(syncKey)])
                    try exec("UPDATE clipboard_items SET remote_file_state='failed' WHERE sync_key=? AND remote_file_state IS NOT NULL;", [.text(syncKey)])
                }
            }
        }
    }

    func requestManualAction(syncKey: String, channel: String, action: CardSyncAction) {
        writeQueue.sync {
            let now = Self.timestamp(Date())
            try? transaction {
                // 读取当前条目状态：单通道操作绝不无条件推进共享 local_seq 或将已 ready 状态退回 pending_state
                guard let info = try queryOneThrowing("""
                SELECT CASE WHEN si.prep_state='pending_content' OR (si.item_key IS NULL AND i.kind='files' AND NOT EXISTS(SELECT 1 FROM sync_item_blobs b WHERE b.sync_key=si.sync_key AND b.optional=0)) THEN 1 ELSE 0 END,
                       si.local_seq, si.prep_state, si.sync_eligible
                FROM sync_items si LEFT JOIN clipboard_items i ON i.sync_key=si.sync_key
                WHERE si.sync_key=? LIMIT 1;
                """, [.text(syncKey)], on: writeDB, { ($0.bool(0), $0.int64(1), $0.text(2), $0.bool(3)) }) else { return }

                let (isUnfinalizedDraft, curLocalSeq, curPrepState, curSyncEligible) = info
                let needsReseal = !isUnfinalizedDraft && (curPrepState == "failed" || !curSyncEligible)
                let nextPrep = isUnfinalizedDraft ? "pending_content" : (needsReseal ? "pending_state" : curPrepState)

                switch action {
                case .download:
                    try exec("UPDATE sync_items SET needs_blob_pull=1, updated_at=? WHERE sync_key=?;", [.text(now), .text(syncKey)])
                case .upload, .retry:
                    let effectiveSeq = curLocalSeq > 0 ? curLocalSeq : (try nextLocalSeqUnlocked())
                    let isUpload = action == .upload
                    var setClauses = ["local_seq=?", "prep_state=?", "prep_error=NULL", "updated_at=?"]
                    if isUpload { setClauses.append("sync_eligible=1") }
                    if channel == "hub" {
                        setClauses.append(isUpload
                            ? "cloud_blob_policy='requested'"
                            : "cloud_blob_policy=CASE WHEN cloud_blob_policy='blocked' THEN 'requested' ELSE cloud_blob_policy END")
                    }
                    try exec(
                        "UPDATE sync_items SET \(setClauses.joined(separator: ", ")) WHERE sync_key=?;",
                        [.int64(effectiveSeq), .text(nextPrep), .text(now), .text(syncKey)]
                    )
                    if channel == "hub" {
                        // 仅重置 hub 通道自身，绝不污染 LAN 绿标
                        try exec("""
                        INSERT INTO sync_item_targets(sync_key,target_id,confirmed_content,pushed_local_seq,remote_seq,pending_complete_ack,last_error,attempts,next_retry_at,updated_at)
                        VALUES(?,'hub','none',0,0,0,NULL,0,NULL,?)
                        ON CONFLICT(sync_key,target_id) DO UPDATE SET
                            pushed_local_seq=CASE WHEN ? = 1 OR confirmed_content='none' OR last_error IS NOT NULL THEN 0 ELSE pushed_local_seq END,
                            last_error=NULL, next_retry_at=NULL, attempts=0, updated_at=excluded.updated_at;
                        """, [.text(syncKey), .text(now), .bool(needsReseal)])
                    } else {
                        // 仅重置 peer:* 通道目标，绝不污染 Hub 绿标
                        try exec(
                            "UPDATE sync_item_targets SET pushed_local_seq=0, last_error=NULL, next_retry_at=NULL, attempts=0, updated_at=? WHERE sync_key=? AND target_id LIKE 'peer:%';",
                            [.text(now), .text(syncKey)]
                        )
                    }
                case .none:
                    break
                }
            }
        }
    }

    func pendingDraftFileItems(limit: Int = 16) -> [ClipboardItem] {
        writeQueue.sync {
            let keys = query("""
            SELECT sync_key FROM sync_items
            WHERE entity_kind='item' AND is_present=1 AND prep_state='pending_content'
            ORDER BY local_seq ASC LIMIT ?;
            """, [.int(limit)], on: writeDB) { $0.text(0) }
            return keys.compactMap { loadItemBySyncKeyUnlocked(syncKey: $0) }
        }
    }

    func markDraftPrepError(syncKey: String, error: String) {
        writeQueue.sync {
            try? markPrepErrorUnlocked(syncKey: syncKey, error: error, now: Self.timestamp(Date()))
        }
    }

    func itemsNeedingImageBlobRegistration(limit: Int = 32) -> [ClipboardItem] {
        writeQueue.sync {
            let keys = query("""
            SELECT i.sync_key FROM clipboard_items i
            JOIN sync_items si ON si.sync_key=i.sync_key
            WHERE i.kind='image' AND si.is_present=1 AND si.origin='local'
              AND NOT EXISTS (SELECT 1 FROM sync_item_blobs b WHERE b.sync_key=i.sync_key AND b.optional=0)
            ORDER BY i.updated_at DESC LIMIT ?;
            """, [.int(limit)], on: writeDB) { $0.text(0) }
            return keys.compactMap { loadItemBySyncKeyUnlocked(syncKey: $0) }
        }
    }

    /// 查找尚未登记可选 source_icon Blob 的本机条目（供同步来源应用图标给 Windows / Android）。
    func itemsNeedingSourceIconRegistration(limit: Int = 32) -> [(syncKey: String, iconHash: String)] {
        readQueue.sync {
            query("""
            SELECT i.sync_key, a.icon_hash FROM clipboard_items i
            JOIN clipboard_apps a ON a.id=i.source_app_id
            JOIN sync_items si ON si.sync_key=i.sync_key
            WHERE si.is_present=1 AND si.origin='local' AND si.prep_state IN ('pending_state', 'ready')
              AND a.icon_hash IS NOT NULL AND a.icon_hash <> ''
              AND NOT EXISTS (SELECT 1 FROM sync_item_blobs b WHERE b.sync_key=i.sync_key AND b.role='source_icon')
            ORDER BY i.updated_at DESC LIMIT ?;
            """, [.int(limit)], on: readDB) { ($0.text(0), $0.text(1)) }
        }
    }
}
