import Foundation
import SQLite3

// MARK: - 来源应用、自定义分组、剪贴板 CRUD 与批量列表查询（零 N+1）

extension Database {
    public func upsertApp(_ app: ClipboardAppRecord) {
        writeQueue.sync {
            let now = Self.timestamp(Date())
            withStatement("""
            INSERT INTO clipboard_apps (id,name,icon_hash,accent_start,accent_end,platform,created_at,updated_at)
            VALUES (?,?,?,?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET name=excluded.name,
              icon_hash=COALESCE(excluded.icon_hash,clipboard_apps.icon_hash),
              accent_start=excluded.accent_start, accent_end=excluded.accent_end,
              platform=excluded.platform, updated_at=excluded.updated_at;
            """, on: writeDB) { st in
                bindText(st, 1, app.id); bindText(st, 2, app.name)
                bindOptionalText(st, 3, app.iconHash)
                bindText(st, 4, app.accentStart); bindText(st, 5, app.accentEnd)
                bindText(st, 6, app.platform); bindText(st, 7, now); bindText(st, 8, now)
                sqlite3_step(st)
            }
        }
    }

    public func listApps() -> [ClipboardAppRecord] {
        readQueue.sync {
            var result: [ClipboardAppRecord] = []
            withStatement("SELECT id,name,icon_hash,COALESCE(accent_start,'#2B8FF7'),COALESCE(accent_end,'#1B80F4'),platform FROM clipboard_apps;", on: readDB) { st in
                while sqlite3_step(st) == SQLITE_ROW {
                    result.append(.init(
                        id: colText(st, 0), name: colText(st, 1),
                        iconHash: colOptionalText(st, 2), accentStart: colText(st, 3),
                        accentEnd: colText(st, 4), platform: colText(st, 5)
                    ))
                }
            }
            return result
        }
    }

    public func listGroups() -> [ClipboardGroup] {
        readQueue.sync {
            var result: [ClipboardGroup] = []
            withStatement("SELECT id,name,icon,is_hidden,sort_order FROM clipboard_groups ORDER BY sort_order,created_at,id;", on: readDB) { st in
                while sqlite3_step(st) == SQLITE_ROW {
                    result.append(.init(
                        id: colText(st, 0), name: colText(st, 1), icon: colText(st, 2),
                        isHidden: sqlite3_column_int(st, 3) != 0,
                        sortOrder: Int(sqlite3_column_int64(st, 4))
                    ))
                }
            }
            return result
        }
    }

    public func upsertGroup(_ group: ClipboardGroup) {
        writeQueue.sync {
            let now = Self.timestamp(Date())
            try? transaction {
                try withThrowingStatement("""
                INSERT INTO clipboard_groups (id,name,icon,is_hidden,sort_order,created_at,updated_at)
                VALUES (?,?,?,?,?,?,?)
                ON CONFLICT(id) DO UPDATE SET name=excluded.name,icon=excluded.icon,
                  is_hidden=excluded.is_hidden,sort_order=excluded.sort_order,
                  updated_at=excluded.updated_at;
                """, on: writeDB) { st in
                    bindText(st, 1, group.id); bindText(st, 2, group.name); bindText(st, 3, group.icon)
                    sqlite3_bind_int(st, 4, group.isHidden ? 1 : 0)
                    sqlite3_bind_int64(st, 5, Int64(group.sortOrder))
                    bindText(st, 6, now); bindText(st, 7, now); try requireDone(st)
                }
                let lamport = try nextLamportUnlocked()
                let localSeq = try nextLocalSeqUnlocked()
                let dev = localDeviceId.isEmpty ? "local" : localDeviceId
                try withThrowingStatement("""
                INSERT INTO sync_items(
                    sync_key,entity_kind,item_id,item_key,origin,is_present,is_sensitive,is_protected,
                    content_ver_seq,content_ver_device,presence_ver_seq,presence_ver_device,
                    local_seq,hub_rev,payload_updated_at_ms,prep_state,prep_error,history_backfill,sync_eligible,updated_at
                ) VALUES(?,'group',?,NULL,'local',1,0,1,?,?,?,?,?,0,?,'pending_state',NULL,0,1,?)
                ON CONFLICT(sync_key) DO UPDATE SET
                    item_id=excluded.item_id, is_present=1, is_protected=1, sync_eligible=1,
                    content_ver_seq=excluded.content_ver_seq, content_ver_device=excluded.content_ver_device,
                    presence_ver_seq=excluded.presence_ver_seq, presence_ver_device=excluded.presence_ver_device,
                    local_seq=excluded.local_seq, payload_updated_at_ms=excluded.payload_updated_at_ms,
                    prep_state='pending_state', prep_error=NULL, updated_at=excluded.updated_at;
                """, on: writeDB) { st in
                    bindText(st, 1, group.id); bindText(st, 2, group.id)
                    sqlite3_bind_int64(st, 3, lamport); bindText(st, 4, dev)
                    sqlite3_bind_int64(st, 5, lamport); bindText(st, 6, dev)
                    sqlite3_bind_int64(st, 7, localSeq); sqlite3_bind_int64(st, 8, Self.nowMs())
                    bindText(st, 9, now); try requireDone(st)
                }
            }
        }
    }

    public func deleteGroup(groupId: String) {
        writeQueue.sync {
            let now = Self.timestamp(Date())
            try? transaction {
                var affectedItemIds: [String] = []
                try withThrowingStatement("SELECT id FROM clipboard_items WHERE group_id=?;", on: writeDB) { st in
                    bindText(st, 1, groupId)
                    while sqlite3_step(st) == SQLITE_ROW { affectedItemIds.append(colText(st, 0)) }
                }
                for itemId in affectedItemIds {
                    try mutateItemMetadataUnlocked(itemId: itemId, field: .groupRef, deviceId: localDeviceId) {
                        try withThrowingStatement("UPDATE clipboard_items SET group_id=NULL,updated_by_device_id=?,meta_updated_at=? WHERE id=?;", on: writeDB) { st in
                            bindText(st, 1, localDeviceId); bindText(st, 2, now); bindText(st, 3, itemId); try requireDone(st)
                        }
                    }
                }
                try withThrowingStatement("DELETE FROM clipboard_groups WHERE id=?;", on: writeDB) { st in
                    bindText(st, 1, groupId); try requireDone(st)
                }
                let lamport = try nextLamportUnlocked()
                let localSeq = try nextLocalSeqUnlocked()
                let dev = localDeviceId.isEmpty ? "local" : localDeviceId
                try withThrowingStatement("""
                INSERT INTO sync_items(
                    sync_key,entity_kind,item_id,item_key,origin,is_present,is_sensitive,is_protected,
                    presence_ver_seq,presence_ver_device,local_seq,hub_rev,payload_updated_at_ms,
                    prep_state,prep_error,history_backfill,sync_eligible,updated_at
                ) VALUES(?,'group',NULL,NULL,'local',0,0,1,?,?,?,0,?,'pending_state',NULL,0,1,?)
                ON CONFLICT(sync_key) DO UPDATE SET
                    item_id=NULL, is_present=0, is_protected=1, sync_eligible=1,
                    presence_ver_seq=excluded.presence_ver_seq, presence_ver_device=excluded.presence_ver_device,
                    local_seq=excluded.local_seq, payload_updated_at_ms=excluded.payload_updated_at_ms,
                    prep_state='pending_state', prep_error=NULL, updated_at=excluded.updated_at;
                """, on: writeDB) { st in
                    bindText(st, 1, groupId)
                    sqlite3_bind_int64(st, 2, lamport); bindText(st, 3, dev)
                    sqlite3_bind_int64(st, 4, localSeq); sqlite3_bind_int64(st, 5, Self.nowMs())
                    bindText(st, 6, now); try requireDone(st)
                }
            }
        }
    }

    // MARK: - 剪贴板本机采集（含墓碑复活全 7 向量重置、HTML/纯文本无损升级与敏感采集态隔离）

    @discardableResult
    public func insertLocalCapture(_ item: ClipboardItem, draftFiles: Bool = false) throws -> Bool {
        try validateRichContent(item)
        return try writeQueue.sync {
            var insertedNew = false
            try transaction {
                let now = Self.timestamp(item.updatedAt)
                let dev = item.contentDeviceId.lowercased()
                let lamport = try nextLamportUnlocked()
                let localSeq = try nextLocalSeqUnlocked()
                // 敏感条目在关闭敏感同步期间采集时永久置 sync_eligible=0，后续开启敏感同步绝不追溯回推
                let syncEligible = (!item.isSensitive || syncSensitiveEnabled) ? 1 : 0

                var existingId: String?
                var existingSyncKey: String?
                var existingRich: String?
                if draftFiles {
                    try withThrowingStatement(
                        "SELECT id,sync_key,rich_content FROM clipboard_items WHERE sync_key=? OR (kind='files' AND content_hash=?) LIMIT 1;",
                        on: writeDB
                    ) { st in
                        bindText(st, 1, item.syncKey); bindText(st, 2, item.contentHash)
                        if sqlite3_step(st) == SQLITE_ROW {
                            existingId = colText(st, 0)
                            existingSyncKey = colText(st, 1)
                            existingRich = colOptionalText(st, 2)
                        }
                    }
                } else {
                    try withThrowingStatement(
                        "SELECT id,sync_key,rich_content FROM clipboard_items WHERE sync_key=? LIMIT 1;",
                        on: writeDB
                    ) { st in
                        bindText(st, 1, item.syncKey)
                        if sqlite3_step(st) == SQLITE_ROW {
                            existingId = colText(st, 0)
                            existingSyncKey = colText(st, 1)
                            existingRich = colOptionalText(st, 2)
                        }
                    }
                }
                if let eid = existingId, let eSyncKey = existingSyncKey {
                    let upgradeRich = (existingRich == nil && item.richContent != nil && item.kind == .text)
                    if upgradeRich {
                        try withThrowingStatement("""
                        UPDATE clipboard_items SET sub_kind=?,rich_content=?,updated_at=?,use_count=use_count+1,source_revision=?
                        WHERE id=?;
                        """, on: writeDB) { st in
                            bindOptionalText(st, 1, item.subKind?.rawValue)
                            bindOptionalText(st, 2, item.richContent)
                            bindText(st, 3, now); bindText(st, 4, item.sourceRevision); bindText(st, 5, eid)
                            try requireDone(st)
                        }
                    } else {
                        try withThrowingStatement(
                            "UPDATE clipboard_items SET updated_at=?,use_count=use_count+1,source_revision=? WHERE id=?;",
                            on: writeDB
                        ) { st in
                            bindText(st, 1, now); bindText(st, 2, item.sourceRevision); bindText(st, 3, eid)
                            try requireDone(st)
                        }
                    }
                    try withThrowingStatement("""
                    UPDATE sync_items SET
                        content_ver_seq=?, content_ver_device=?, local_seq=?, payload_updated_at_ms=?,
                        sync_eligible=CASE WHEN ?=1 THEN 1 ELSE sync_eligible END,
                        prep_state=CASE
                            WHEN prep_state='pending_content'
                              OR (?=1 AND item_key IS NULL AND NOT EXISTS(SELECT 1 FROM sync_item_blobs b WHERE b.sync_key=sync_items.sync_key AND b.optional=0))
                            THEN 'pending_content'
                            ELSE 'pending_state'
                        END,
                        prep_error=NULL, updated_at=?
                    WHERE sync_key=?;
                    """, on: writeDB) { st in
                        sqlite3_bind_int64(st, 1, lamport); bindText(st, 2, dev)
                        sqlite3_bind_int64(st, 3, localSeq); sqlite3_bind_int64(st, 4, Self.nowMs())
                        sqlite3_bind_int(st, 5, Int32(syncEligible))
                        sqlite3_bind_int(st, 6, draftFiles ? 1 : 0)
                        bindText(st, 7, now); bindText(st, 8, eSyncKey)
                        try requireDone(st)
                    }
                    return
                }

                try insertClipboardItemRowUnlocked(item)
                let prepState = draftFiles ? "pending_content" : "pending_state"
                let localState = item.kind == .files ? "external" : "managed"
                let policy: String
                if item.kind == .text {
                    policy = "auto"
                } else if autoUploadThresholdBytes > 0 && item.sizeBytes <= autoUploadThresholdBytes {
                    policy = "auto"
                } else {
                    policy = "defer"
                }
                let isProt = (item.isPinned || item.isFavorite) ? 1 : 0
                try withThrowingStatement("""
                INSERT INTO sync_items(
                    sync_key,entity_kind,item_id,item_key,origin,is_present,is_sensitive,is_protected,
                    content_ver_seq,content_ver_device,presence_ver_seq,presence_ver_device,
                    favorite_ver_seq,favorite_ver_device,pinned_ver_seq,pinned_ver_device,
                    note_ver_seq,note_ver_device,group_ref_ver_seq,group_ref_ver_device,
                    sensitive_ver_seq,sensitive_ver_device,
                    local_seq,hub_rev,payload_updated_at_ms,prep_state,prep_error,
                    history_backfill,sync_eligible,cloud_blob_policy,local_state,needs_blob_pull,updated_at
                ) VALUES(?,'item',?,NULL,'local',1,?,?,
                    ?,?,?,?,?,?,?,?,?,?,?,?,?,?,
                    ?,0,?,?,NULL,0,?,?,?,0,?)
                ON CONFLICT(sync_key) DO UPDATE SET
                    item_id=excluded.item_id,
                    origin='local',
                    is_present=1,
                    is_sensitive=excluded.is_sensitive,
                    is_protected=excluded.is_protected,
                    sync_eligible=excluded.sync_eligible,
                    content_ver_seq=excluded.content_ver_seq, content_ver_device=excluded.content_ver_device,
                    presence_ver_seq=excluded.presence_ver_seq, presence_ver_device=excluded.presence_ver_device,
                    favorite_ver_seq=excluded.favorite_ver_seq, favorite_ver_device=excluded.favorite_ver_device,
                    pinned_ver_seq=excluded.pinned_ver_seq, pinned_ver_device=excluded.pinned_ver_device,
                    note_ver_seq=excluded.note_ver_seq, note_ver_device=excluded.note_ver_device,
                    group_ref_ver_seq=excluded.group_ref_ver_seq, group_ref_ver_device=excluded.group_ref_ver_device,
                    sensitive_ver_seq=excluded.sensitive_ver_seq, sensitive_ver_device=excluded.sensitive_ver_device,
                    local_seq=excluded.local_seq,
                    payload_updated_at_ms=excluded.payload_updated_at_ms,
                    prep_state=excluded.prep_state,
                    prep_error=NULL,
                    cloud_blob_policy=excluded.cloud_blob_policy,
                    local_state=excluded.local_state,
                    needs_blob_pull=0,
                    updated_at=excluded.updated_at;
                """, on: writeDB) { st in
                    bindText(st, 1, item.syncKey); bindText(st, 2, item.id)
                    sqlite3_bind_int(st, 3, item.isSensitive ? 1 : 0)
                    sqlite3_bind_int(st, 4, Int32(isProt))
                    for i in stride(from: 5, through: 17, by: 2) {
                        sqlite3_bind_int64(st, Int32(i), lamport)
                        bindText(st, Int32(i + 1), dev)
                    }
                    sqlite3_bind_int64(st, 19, localSeq)
                    sqlite3_bind_int64(st, 20, Self.nowMs())
                    bindText(st, 21, prepState)
                    sqlite3_bind_int(st, 22, Int32(syncEligible))
                    bindText(st, 23, policy)
                    bindText(st, 24, localState)
                    bindText(st, 25, now)
                    try requireDone(st)
                }
                insertedNew = true
            }
            return insertedNew
        }
    }

    /// 两阶段文件定型：将快速草稿 UUIDv7 单事务原子升级/合并为确定性 UUIDv5 sync_key，并登记单 Blob 分块哈希清单。
    public func finalizeDraftFilesItem(
        draftSyncKey: String,
        finalSyncKey: String,
        contentHash: String,
        totalBytes: Int64,
        blob: StoredSyncBlob,
        keys: DerivedKeys
    ) throws -> String {
        try writeQueue.sync {
            var resolvedSyncKey = finalSyncKey
            try transaction {
                let now = Self.timestamp(Date())
                let finalItemKey = SyncCrypto.itemKey(syncKey: finalSyncKey, itemKeySecret: keys.itemKeySecret)
                let policy: String = (autoUploadThresholdBytes > 0 && blob.plaintextBytes <= autoUploadThresholdBytes) ? "auto" : "defer"

                if draftSyncKey != finalSyncKey {
                    var existingLiveId: String?
                    try withThrowingStatement("SELECT id FROM clipboard_items WHERE sync_key=? LIMIT 1;", on: writeDB) { st in
                        bindText(st, 1, finalSyncKey)
                        if sqlite3_step(st) == SQLITE_ROW { existingLiveId = colText(st, 0) }
                    }
                    if let existingLiveId {
                        try withThrowingStatement("DELETE FROM clipboard_items WHERE sync_key=?;", on: writeDB) { st in
                            bindText(st, 1, draftSyncKey); try requireDone(st)
                        }
                        try withThrowingStatement("DELETE FROM sync_items WHERE sync_key=?;", on: writeDB) { st in
                            bindText(st, 1, draftSyncKey); try requireDone(st)
                        }
                        let lamport = try nextLamportUnlocked()
                        let localSeq = try nextLocalSeqUnlocked()
                        try withThrowingStatement(
                            "UPDATE clipboard_items SET updated_at=?,use_count=use_count+1,size_bytes=? WHERE id=?;",
                            on: writeDB
                        ) { st in
                            bindText(st, 1, now); sqlite3_bind_int64(st, 2, totalBytes)
                            bindText(st, 3, existingLiveId)
                            try requireDone(st)
                        }
                        try withThrowingStatement("""
                        UPDATE sync_items SET
                            item_key=?, content_ver_seq=?, content_ver_device=?, local_seq=?,
                            payload_updated_at_ms=?, prep_state='pending_state', prep_error=NULL,
                            cloud_blob_policy=CASE WHEN cloud_blob_policy='requested' THEN 'requested' ELSE ? END, updated_at=?
                        WHERE sync_key=?;
                        """, on: writeDB) { st in
                            bindText(st, 1, finalItemKey); sqlite3_bind_int64(st, 2, lamport)
                            bindText(st, 3, localDeviceId); sqlite3_bind_int64(st, 4, localSeq)
                            sqlite3_bind_int64(st, 5, Self.nowMs()); bindText(st, 6, policy)
                            bindText(st, 7, now); bindText(st, 8, finalSyncKey); try requireDone(st)
                        }
                    } else {
                        // 保留草稿上的可选 Blob 与旧墓碑的 hub_rev，并分配最新 Lamport 重置全 7 向量防复活回退
                        let draftOptionalBlobs = loadBlobsForSyncKeyUnlocked(syncKey: draftSyncKey).filter(\.optional)
                        var oldHubRev: Int64 = 0
                        try withThrowingStatement("SELECT hub_rev FROM sync_items WHERE sync_key=? LIMIT 1;", on: writeDB) { st in
                            bindText(st, 1, finalSyncKey)
                            if sqlite3_step(st) == SQLITE_ROW { oldHubRev = sqlite3_column_int64(st, 0) }
                        }
                        let lamport = try nextLamportUnlocked()
                        let localSeq = try nextLocalSeqUnlocked()
                        let dev = localDeviceId.isEmpty ? "local" : localDeviceId
                        try withThrowingStatement("DELETE FROM sync_items WHERE sync_key=? AND is_present=0;", on: writeDB) { st in
                            bindText(st, 1, finalSyncKey); try requireDone(st)
                        }
                        try withThrowingStatement("""
                        INSERT INTO sync_items(
                            sync_key,entity_kind,item_id,item_key,origin,is_present,is_sensitive,is_protected,
                            content_ver_seq,content_ver_device,presence_ver_seq,presence_ver_device,
                            favorite_ver_seq,favorite_ver_device,pinned_ver_seq,pinned_ver_device,
                            note_ver_seq,note_ver_device,group_ref_ver_seq,group_ref_ver_device,
                            sensitive_ver_seq,sensitive_ver_device,
                            local_seq,hub_rev,payload_updated_at_ms,prep_state,prep_error,
                            history_backfill,sync_eligible,cloud_blob_policy,local_state,
                            needs_blob_pull,updated_at
                        )
                        SELECT
                            ?,entity_kind,item_id,?,origin,is_present,is_sensitive,is_protected,
                            ?,?,?,?,?,?,?,?,?,?,?,?,?,?,
                            ?,?,?,'pending_state',NULL,
                            history_backfill,sync_eligible,?,?,
                            needs_blob_pull,?
                        FROM sync_items WHERE sync_key=?;
                        """, on: writeDB) { st in
                            bindText(st, 1, finalSyncKey); bindText(st, 2, finalItemKey)
                            for i in stride(from: 3, through: 15, by: 2) {
                                sqlite3_bind_int64(st, Int32(i), lamport)
                                bindText(st, Int32(i + 1), dev)
                            }
                            sqlite3_bind_int64(st, 17, localSeq)
                            sqlite3_bind_int64(st, 18, oldHubRev)
                            sqlite3_bind_int64(st, 19, Self.nowMs())
                            bindText(st, 20, policy)
                            bindText(st, 21, blob.isZip ? "managed" : "external")
                            bindText(st, 22, now)
                            bindText(st, 23, draftSyncKey)
                            try requireDone(st)
                        }
                        for opt in draftOptionalBlobs {
                            try upsertSyncBlobUnlocked(opt, syncKey: finalSyncKey, authoritativeCloud: false, now: now)
                        }
                        try withThrowingStatement("DELETE FROM sync_items WHERE sync_key=?;", on: writeDB) { st in
                            bindText(st, 1, draftSyncKey); try requireDone(st)
                        }
                        try withThrowingStatement("""
                        UPDATE clipboard_items SET sync_key=?,content_hash=?,size_bytes=? WHERE sync_key=?;
                        """, on: writeDB) { st in
                            bindText(st, 1, finalSyncKey); bindText(st, 2, contentHash)
                            sqlite3_bind_int64(st, 3, totalBytes)
                            bindText(st, 4, draftSyncKey); try requireDone(st)
                        }
                    }
                } else {
                    try withThrowingStatement("UPDATE clipboard_items SET content_hash=?,size_bytes=? WHERE sync_key=?;", on: writeDB) { st in
                        bindText(st, 1, contentHash); sqlite3_bind_int64(st, 2, totalBytes)
                        bindText(st, 3, finalSyncKey); try requireDone(st)
                    }
                    try withThrowingStatement("""
                    UPDATE sync_items SET item_key=?,prep_state='pending_state',prep_error=NULL,cloud_blob_policy=?,local_state=?,updated_at=?
                    WHERE sync_key=?;
                    """, on: writeDB) { st in
                        bindText(st, 1, finalItemKey); bindText(st, 2, policy)
                        bindText(st, 3, blob.isZip ? "managed" : "external")
                        bindText(st, 4, now); bindText(st, 5, finalSyncKey)
                        try requireDone(st)
                    }
                }
                try upsertSyncBlobUnlocked(blob, syncKey: finalSyncKey, authoritativeCloud: false, now: now)
                try pruneUnreferencedBlobsUnlocked()
                resolvedSyncKey = finalSyncKey
            }
            return resolvedSyncKey
        }
    }

    public func registerLocalBlob(syncKey: String, blob: StoredSyncBlob) throws {
        try writeQueue.sync {
            try transaction {
                let now = Self.timestamp(Date())
                try upsertSyncBlobUnlocked(blob, syncKey: syncKey, authoritativeCloud: false, now: now)
                // 防撕裂守卫：若条目已提前密封为 ready，挂接新 Blob 后同事务推进 local_seq 并置回 pending_state 重封
                var wasReady = false
                withStatement("SELECT 1 FROM sync_items WHERE sync_key=? AND prep_state='ready' LIMIT 1;", on: writeDB) { st in
                    bindText(st, 1, syncKey)
                    if sqlite3_step(st) == SQLITE_ROW { wasReady = true }
                }
                if wasReady {
                    let nextSeq = try nextLocalSeqUnlocked()
                    try withThrowingStatement(
                        "UPDATE sync_items SET local_seq=?, payload_updated_at_ms=?, prep_state='pending_state', prep_error=NULL, updated_at=? WHERE sync_key=?;",
                        on: writeDB
                    ) { st in
                        sqlite3_bind_int64(st, 1, nextSeq)
                        sqlite3_bind_int64(st, 2, Self.nowMs())
                        bindText(st, 3, now)
                        bindText(st, 4, syncKey)
                        try requireDone(st)
                    }
                }
            }
        }
    }

    // MARK: - 主列表查询与 FTS5 trigram 搜索（单页 1 次批量查 sync_item_targets，彻底消除 N+1）

    public func queryItems(
        tab: ClipboardFilterTab,
        groupId: String?,
        sourceAppId: String? = nil,
        keyword: String,
        sort: ClipboardSort,
        limit: Int = 80,
        onlinePeerIds: Set<String> = []
    ) -> [ClipboardItem] {
        readQueue.sync {
            var clauses: [String] = []
            var bindings: [String] = []
            switch tab {
            case .all: break
            case .text: clauses.append("i.kind='text'")
            case .image: clauses.append("i.kind='image'")
            case .files: clauses.append("i.kind='files'")
            case .favorite: clauses.append("i.is_favorite=1")
            }
            if let groupId, !groupId.isEmpty { clauses.append("i.group_id=?"); bindings.append(groupId) }
            if let sourceAppId, !sourceAppId.isEmpty { clauses.append("i.source_app_id=?"); bindings.append(sourceAppId) }

            let tokens = keyword.split(whereSeparator: \Character.isWhitespace).map(String.init)
            if !tokens.isEmpty {
                if tokens.contains(where: { $0.unicodeScalars.count < 3 }) {
                    for token in tokens {
                        clauses.append("(COALESCE(i.search_text,'') LIKE ? ESCAPE '\\' OR COALESCE(i.note,'') LIKE ? ESCAPE '\\' OR COALESCE(i.summary,'') LIKE ? ESCAPE '\\')")
                        let pattern = "%\(Self.escapeLike(token))%"
                        bindings.append(pattern); bindings.append(pattern); bindings.append(pattern)
                    }
                } else {
                    clauses.append("i.sync_key IN (SELECT sync_key FROM clipboard_items_fts WHERE clipboard_items_fts MATCH ?)")
                    bindings.append(tokens.map { "\"\($0.replacingOccurrences(of: "\"", with: "\"\""))\"" }.joined(separator: " "))
                }
            }

            let whereClause = clauses.isEmpty ? "" : "WHERE \(clauses.joined(separator: " AND "))"
            let order: String
            switch sort {
            case .updatedAtDesc: order = "i.is_pinned DESC,i.updated_at DESC,i.id DESC"
            case .createdAtDesc: order = "i.is_pinned DESC,i.created_at DESC,i.id DESC"
            case .useCountDesc: order = "i.is_pinned DESC,i.use_count DESC,i.id DESC"
            }

            let sql = """
            SELECT i.id,i.sync_key,i.kind,i.sub_kind,i.group_id,
              i.source_app_id,a.name,a.icon_hash,COALESCE(a.accent_start,'#2563EB'),COALESCE(a.accent_end,'#3B82F6'),
              i.source_revision,i.content_device_id,i.content_device_name,i.updated_by_device_id,
              CASE WHEN i.kind='text' THEN COALESCE(i.summary,'') ELSE i.content END,
              i.content_hash,i.perceptual_hash,COALESCE(i.summary,''),i.text_char_count,
              i.file_types,i.size_bytes,i.width,i.height,i.thumbnail_file,
              i.use_count,i.is_favorite,i.is_pinned,i.is_sensitive,i.note,i.remote_file_state,
              i.platform,i.created_at,i.updated_at,i.meta_updated_at,
              COALESCE(si.prep_state,'ready'), si.prep_error, COALESCE(si.origin,'local'), COALESCE(si.sync_eligible,1),
              COALESCE(si.cloud_blob_policy,'auto'), COALESCE(si.local_state,'managed'), COALESCE(si.local_seq,0),
              COALESCE((SELECT 1 FROM sync_item_blobs b WHERE b.sync_key=i.sync_key AND b.optional=0 LIMIT 1), 0),
              COALESCE((SELECT MIN(b.local_available) FROM sync_item_blobs b WHERE b.sync_key=i.sync_key AND b.optional=0), 1),
              COALESCE((SELECT MIN(sb.cloud_available) FROM sync_item_blobs b JOIN sync_blobs sb ON sb.blob_id=b.blob_id WHERE b.sync_key=i.sync_key AND b.optional=0), 0),
              COALESCE(th.confirmed_content,'none'), th.pushed_local_seq, th.last_error
            FROM clipboard_items i
            LEFT JOIN clipboard_apps a ON a.id=i.source_app_id
            LEFT JOIN sync_items si ON si.sync_key=i.sync_key
            LEFT JOIN sync_item_targets th ON th.sync_key=i.sync_key AND th.target_id='hub'
            \(whereClause)
            ORDER BY \(order)
            LIMIT \(max(1, limit));
            """

            var items: [ClipboardItem] = []
            var localSeqBySyncKey: [String: Int64] = [:]
            withStatement(sql, on: readDB) { st in
                for (index, value) in bindings.enumerated() { bindText(st, Int32(index + 1), value) }
                while sqlite3_step(st) == SQLITE_ROW {
                    let syncKey = colText(st, 1)
                    let localSeq = sqlite3_column_int64(st, 40)
                    let hubHasTargetRow = sqlite3_column_type(st, 45) != SQLITE_NULL
                    let hubPushedSeq = hubHasTargetRow ? sqlite3_column_int64(st, 45) : -1
                    localSeqBySyncKey[syncKey] = localSeq
                    items.append(ClipboardItem(
                        id: colText(st, 0), syncKey: syncKey,
                        kind: ClipboardKind(rawValue: colText(st, 2)) ?? .text,
                        subKind: colOptionalText(st, 3).flatMap(ClipboardSubKind.init(rawValue:)),
                        groupId: colOptionalText(st, 4), sourceAppId: colOptionalText(st, 5),
                        sourceAppName: colOptionalText(st, 6), sourceAppIconHash: colOptionalText(st, 7),
                        sourceAppAccentStart: colText(st, 8), sourceAppAccentEnd: colText(st, 9),
                        sourceRevision: colText(st, 10), contentDeviceId: colText(st, 11),
                        contentDeviceName: colText(st, 12), updatedByDeviceId: colText(st, 13),
                        content: colText(st, 14), richContent: nil, contentHash: colText(st, 15),
                        perceptualHash: colOptionalText(st, 16), summary: colText(st, 17),
                        textCharCount: Int(sqlite3_column_int64(st, 18)), searchText: nil,
                        fileTypes: colOptionalText(st, 19), sizeBytes: sqlite3_column_int64(st, 20),
                        width: colOptionalInt(st, 21), height: colOptionalInt(st, 22),
                        thumbnailFile: colOptionalText(st, 23), useCount: Int(sqlite3_column_int64(st, 24)),
                        isFavorite: sqlite3_column_int(st, 25) != 0,
                        isPinned: sqlite3_column_int(st, 26) != 0,
                        isSensitive: sqlite3_column_int(st, 27) != 0,
                        note: colOptionalText(st, 28),
                        remoteFileState: colOptionalText(st, 29), platform: colText(st, 30),
                        createdAt: Self.date(colText(st, 31)), updatedAt: Self.date(colText(st, 32)),
                        metaUpdatedAt: Self.date(colText(st, 33)), deletedAt: nil,
                        syncFacts: SyncItemFacts(
                            prepState: colText(st, 34),
                            prepError: colOptionalText(st, 35),
                            origin: colText(st, 36),
                            syncEligible: sqlite3_column_int(st, 37) != 0,
                            cloudBlobPolicy: colText(st, 38),
                            localState: colText(st, 39),
                            hasRequiredBlob: sqlite3_column_int(st, 41) != 0,
                            localAvailable: sqlite3_column_int(st, 42) != 0,
                            cloudBlobAvailable: sqlite3_column_int(st, 43) != 0,
                            lanConfirmedContent: "none",
                            lanPushedUpToDate: false,
                            lanAllOnlineComplete: false,
                            lanLastError: nil,
                            hubConfirmedContent: colText(st, 44),
                            hubPushedUpToDate: hubHasTargetRow && hubPushedSeq >= localSeq,
                            hubLastError: colOptionalText(st, 46)
                        )
                    ))
                }
            }

            guard !items.isEmpty else { return items }
            let lanSummaries = batchLoadLANTargetSummariesReadUnlocked(
                syncKeys: items.map(\.syncKey),
                localSeqBySyncKey: localSeqBySyncKey,
                onlinePeerIds: onlinePeerIds
            )
            for idx in items.indices {
                if let fact = lanSummaries[items[idx].syncKey] {
                    items[idx].syncFacts.lanConfirmedContent = fact.bestConfirmed
                    items[idx].syncFacts.lanPushedUpToDate = fact.pushedUpToDate
                    items[idx].syncFacts.lanAllOnlineComplete = fact.allOnlineComplete
                    items[idx].syncFacts.lanLastError = fact.lastError
                }
            }
            return items
        }
    }

    private func batchLoadLANTargetSummariesReadUnlocked(
        syncKeys: [String],
        localSeqBySyncKey: [String: Int64],
        onlinePeerIds: Set<String>
    ) -> [String: (bestConfirmed: String, pushedUpToDate: Bool, allOnlineComplete: Bool, lastError: String?)] {
        guard !syncKeys.isEmpty else { return [:] }
        var rowsByKey: [String: [(peerId: String, confirmed: String, pushedSeq: Int64, err: String?)]] = [:]
        // 过滤掉已撤销设备，并按单次 IN 批量查询消除 N+1
        let placeholders = Array(repeating: "?", count: syncKeys.count).joined(separator: ",")
        let sql = """
        SELECT t.sync_key, t.target_id, t.confirmed_content, t.pushed_local_seq, t.last_error
        FROM sync_item_targets t
        LEFT JOIN sync_removed_peers r ON r.device_id = SUBSTR(t.target_id, 6)
        WHERE t.sync_key IN (\(placeholders))
          AND t.target_id LIKE 'peer:%'
          AND (r.removed_at_ms IS NULL OR (r.restored_at_ms IS NOT NULL AND r.restored_at_ms >= r.removed_at_ms));
        """
        withStatement(sql, on: readDB) { st in
            for (idx, key) in syncKeys.enumerated() { bindText(st, Int32(idx + 1), key) }
            while sqlite3_step(st) == SQLITE_ROW {
                let sk = colText(st, 0)
                let peerId = String(colText(st, 1).dropFirst("peer:".count))
                rowsByKey[sk, default: []].append((peerId, colText(st, 2), sqlite3_column_int64(st, 3), colOptionalText(st, 4)))
            }
        }
        func rank(_ c: String) -> Int {
            switch c { case "complete": 2; case "metadata": 1; default: 0 }
        }
        var out: [String: (String, Bool, Bool, String?)] = [:]
        out.reserveCapacity(syncKeys.count)
        for sk in syncKeys {
            let rows = rowsByKey[sk] ?? []
            let localSeq = localSeqBySyncKey[sk] ?? 0
            if onlinePeerIds.isEmpty {
                let best = rows.max(by: { rank($0.confirmed) < rank($1.confirmed) })?.confirmed ?? "none"
                let pushed = rows.contains { $0.confirmed == "complete" && $0.pushedSeq >= localSeq }
                out[sk] = (best, pushed, false, nil)
            } else {
                let normalizedOnline = Set(onlinePeerIds.map { $0.lowercased() })
                let onlineRows = rows.filter { normalizedOnline.contains($0.peerId.lowercased()) }
                let best = onlineRows.max(by: { rank($0.confirmed) < rank($1.confirmed) })?.confirmed ?? "none"
                let allPushed = normalizedOnline.allSatisfy { pid in
                    onlineRows.first(where: { $0.peerId.lowercased() == pid }).map { $0.pushedSeq >= localSeq } ?? false
                }
                let allComplete = normalizedOnline.allSatisfy { pid in
                    onlineRows.first(where: { $0.peerId.lowercased() == pid })?.confirmed == "complete"
                }
                let err = onlineRows.compactMap(\.err).first
                out[sk] = (best, allPushed, allComplete, err)
            }
        }
        return out
    }

    public func countItems(tab: ClipboardFilterTab, groupId: String?, sourceAppId: String?, keyword: String) -> Int {
        readQueue.sync {
            var clauses: [String] = []
            var bindings: [String] = []
            switch tab {
            case .all: break
            case .text: clauses.append("i.kind='text'")
            case .image: clauses.append("i.kind='image'")
            case .files: clauses.append("i.kind='files'")
            case .favorite: clauses.append("i.is_favorite=1")
            }
            if let groupId, !groupId.isEmpty { clauses.append("i.group_id=?"); bindings.append(groupId) }
            if let sourceAppId, !sourceAppId.isEmpty { clauses.append("i.source_app_id=?"); bindings.append(sourceAppId) }
            let tokens = keyword.split(whereSeparator: \Character.isWhitespace).map(String.init)
            if !tokens.isEmpty {
                if tokens.contains(where: { $0.unicodeScalars.count < 3 }) {
                    for token in tokens {
                        clauses.append("(COALESCE(i.search_text,'') LIKE ? ESCAPE '\\' OR COALESCE(i.note,'') LIKE ? ESCAPE '\\' OR COALESCE(i.summary,'') LIKE ? ESCAPE '\\')")
                        let pattern = "%\(Self.escapeLike(token))%"
                        bindings.append(pattern); bindings.append(pattern); bindings.append(pattern)
                    }
                } else {
                    clauses.append("i.sync_key IN (SELECT sync_key FROM clipboard_items_fts WHERE clipboard_items_fts MATCH ?)")
                    bindings.append(tokens.map { "\"\($0.replacingOccurrences(of: "\"", with: "\"\""))\"" }.joined(separator: " "))
                }
            }
            let whereClause = clauses.isEmpty ? "" : "WHERE \(clauses.joined(separator: " AND "))"
            var count = 0
            withStatement("SELECT COUNT(*) FROM clipboard_items i \(whereClause);", on: readDB) { st in
                for (idx, val) in bindings.enumerated() { bindText(st, Int32(idx + 1), val) }
                if sqlite3_step(st) == SQLITE_ROW { count = Int(sqlite3_column_int64(st, 0)) }
            }
            return count
        }
    }

    public func fetchFullContent(itemId: String) -> String? {
        fetchTextPayload(itemId: itemId)?.plainText
    }

    public func fetchTextPayload(itemId: String) -> StoredTextPayload? {
        readQueue.sync {
            var result: StoredTextPayload?
            withStatement("SELECT content,rich_content,sub_kind FROM clipboard_items WHERE id=? LIMIT 1;", on: readDB) { st in
                bindText(st, 1, itemId)
                if sqlite3_step(st) == SQLITE_ROW {
                    result = .init(
                        plainText: colText(st, 0), richContent: colOptionalText(st, 1),
                        subKind: colOptionalText(st, 2).flatMap(ClipboardSubKind.init(rawValue:))
                    )
                }
            }
            return result
        }
    }

    public func item(syncKey: String) -> ClipboardItem? {
        writeQueue.sync { loadItemBySyncKeyUnlocked(syncKey: syncKey) }
    }

    public func updateThumbnail(
        syncKey: String,
        sourceRevision: String,
        width: Int,
        height: Int,
        thumbnailFile: String?,
        perceptualHash: String?
    ) -> Bool {
        writeQueue.sync {
            var changed = false
            withStatement("""
            UPDATE clipboard_items SET width=?,height=?,thumbnail_file=?,perceptual_hash=?
            WHERE sync_key=? AND source_revision=?;
            """, on: writeDB) { st in
                sqlite3_bind_int64(st, 1, Int64(width)); sqlite3_bind_int64(st, 2, Int64(height))
                bindOptionalText(st, 3, thumbnailFile); bindOptionalText(st, 4, perceptualHash)
                bindText(st, 5, syncKey); bindText(st, 6, sourceRevision)
                changed = sqlite3_step(st) == SQLITE_DONE && sqlite3_changes(writeDB) == 1
            }
            return changed
        }
    }

    // MARK: - 元数据修改与物理删除（不刷新 updated_at，仅推进对应 CRDT 向量）

    enum CRDTField { case favorite, pinned, note, groupRef, sensitive }

    public func toggleFavorite(itemId: String, deviceId: String) {
        writeQueue.sync {
            let now = Self.timestamp(Date())
            try? transaction {
                try mutateItemMetadataUnlocked(itemId: itemId, field: .favorite, deviceId: deviceId) {
                    try withThrowingStatement("UPDATE clipboard_items SET is_favorite=1-is_favorite,updated_by_device_id=?,meta_updated_at=? WHERE id=?;", on: writeDB) { st in
                        bindText(st, 1, deviceId); bindText(st, 2, now); bindText(st, 3, itemId); try requireDone(st)
                    }
                }
            }
        }
    }

    public func togglePinned(itemId: String, deviceId: String) {
        writeQueue.sync {
            let now = Self.timestamp(Date())
            try? transaction {
                try mutateItemMetadataUnlocked(itemId: itemId, field: .pinned, deviceId: deviceId) {
                    try withThrowingStatement("UPDATE clipboard_items SET is_pinned=1-is_pinned,updated_by_device_id=?,meta_updated_at=? WHERE id=?;", on: writeDB) { st in
                        bindText(st, 1, deviceId); bindText(st, 2, now); bindText(st, 3, itemId); try requireDone(st)
                    }
                }
            }
        }
    }

    public func assignItemToGroup(itemId: String, groupId: String?, deviceId: String) {
        writeQueue.sync {
            let now = Self.timestamp(Date())
            try? transaction {
                try mutateItemMetadataUnlocked(itemId: itemId, field: .groupRef, deviceId: deviceId) {
                    try withThrowingStatement("UPDATE clipboard_items SET group_id=?,updated_by_device_id=?,meta_updated_at=? WHERE id=?;", on: writeDB) { st in
                        bindOptionalText(st, 1, groupId); bindText(st, 2, deviceId); bindText(st, 3, now); bindText(st, 4, itemId); try requireDone(st)
                    }
                }
            }
        }
    }

    public func updateNote(itemId: String, note: String?, deviceId: String, autoFavorite: Bool = false) {
        let shouldFavorite = autoFavorite && !(note?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        writeQueue.sync {
            let now = Self.timestamp(Date())
            try? transaction {
                try mutateItemMetadataUnlocked(itemId: itemId, field: .note, alsoFavorite: shouldFavorite, deviceId: deviceId) {
                    if shouldFavorite {
                        try withThrowingStatement("UPDATE clipboard_items SET note=?,is_favorite=1,updated_by_device_id=?,meta_updated_at=? WHERE id=?;", on: writeDB) { st in
                            bindOptionalText(st, 1, note); bindText(st, 2, deviceId); bindText(st, 3, now); bindText(st, 4, itemId); try requireDone(st)
                        }
                    } else {
                        try withThrowingStatement("UPDATE clipboard_items SET note=?,updated_by_device_id=?,meta_updated_at=? WHERE id=?;", on: writeDB) { st in
                            bindOptionalText(st, 1, note); bindText(st, 2, deviceId); bindText(st, 3, now); bindText(st, 4, itemId); try requireDone(st)
                        }
                    }
                }
            }
        }
    }

    /// 物理移除 clipboard_items 行，同时在 sync_items 写入墓碑（is_present=0, item_id=NULL）推动跨端删除。
    public func softDelete(itemId: String, deviceId: String) {
        writeQueue.sync {
            try? transaction {
                try deleteItemByIdUnlocked(itemId: itemId, deviceId: deviceId)
            }
            cleanupOrphanedManagedFilesUnlocked()
        }
    }

    public func markReused(itemId: String, updateTimestamp: Bool = true) {
        writeQueue.sync {
            let now = Self.timestamp(Date())
            try? transaction {
                var syncKey: String?
                try withThrowingStatement("SELECT sync_key FROM clipboard_items WHERE id=?;", on: writeDB) { st in
                    bindText(st, 1, itemId)
                    if sqlite3_step(st) == SQLITE_ROW { syncKey = colText(st, 0) }
                }
                guard let syncKey else { return }
                let rev = SyncCrypto.uuidV7()
                if updateTimestamp {
                    try withThrowingStatement("UPDATE clipboard_items SET use_count=use_count+1,updated_at=?,source_revision=? WHERE id=?;", on: writeDB) { st in
                        bindText(st, 1, now); bindText(st, 2, rev); bindText(st, 3, itemId); try requireDone(st)
                    }
                } else {
                    try withThrowingStatement("UPDATE clipboard_items SET use_count=use_count+1,source_revision=? WHERE id=?;", on: writeDB) { st in
                        bindText(st, 1, rev); bindText(st, 2, itemId); try requireDone(st)
                    }
                }
                let lamport = try nextLamportUnlocked()
                let localSeq = try nextLocalSeqUnlocked()
                let dev = localDeviceId.isEmpty ? "local" : localDeviceId
                try withThrowingStatement("""
                UPDATE sync_items SET
                    content_ver_seq=?, content_ver_device=?, local_seq=?, payload_updated_at_ms=?,
                    prep_state=CASE WHEN prep_state='pending_content' THEN 'pending_content' ELSE 'pending_state' END,
                    prep_error=NULL,
                    updated_at=?
                WHERE sync_key=?;
                """, on: writeDB) { st in
                    sqlite3_bind_int64(st, 1, lamport); bindText(st, 2, dev)
                    sqlite3_bind_int64(st, 3, localSeq); sqlite3_bind_int64(st, 4, Self.nowMs())
                    bindText(st, 5, now); bindText(st, 6, syncKey); try requireDone(st)
                }
            }
        }
    }

    public func clearItems(
        favoriteOnly: Bool,
        includeFavorites: Bool = false,
        includePinned: Bool = false,
        deviceId: String
    ) {
        writeQueue.sync {
            var conditions: [String] = []
            if favoriteOnly {
                conditions.append("is_favorite=1")
                if !includePinned { conditions.append("is_pinned=0") }
            } else {
                if !includeFavorites { conditions.append("is_favorite=0") }
                if !includePinned { conditions.append("is_pinned=0") }
            }
            let whereClause = conditions.isEmpty ? "" : "WHERE \(conditions.joined(separator: " AND "))"
            try? transaction {
                var ids: [String] = []
                try withThrowingStatement("SELECT id FROM clipboard_items \(whereClause);", on: writeDB) { st in
                    while sqlite3_step(st) == SQLITE_ROW { ids.append(colText(st, 0)) }
                }
                for id in ids {
                    try deleteItemByIdUnlocked(itemId: id, deviceId: deviceId)
                }
            }
            cleanupOrphanedManagedFilesUnlocked()
        }
    }

    func mutateItemMetadataUnlocked(itemId: String, field: CRDTField, alsoFavorite: Bool = false, deviceId: String, body: () throws -> Void) throws {
        var syncKey: String?
        try withThrowingStatement("SELECT sync_key FROM clipboard_items WHERE id=?;", on: writeDB) { st in
            bindText(st, 1, itemId)
            if sqlite3_step(st) == SQLITE_ROW { syncKey = colText(st, 0) }
        }
        guard let syncKey else { return }
        try body()
        var isFav = 0, isPin = 0, isSens = 0
        try withThrowingStatement("SELECT is_favorite,is_pinned,is_sensitive FROM clipboard_items WHERE id=?;", on: writeDB) { st in
            bindText(st, 1, itemId)
            if sqlite3_step(st) == SQLITE_ROW {
                isFav = Int(sqlite3_column_int(st, 0))
                isPin = Int(sqlite3_column_int(st, 1))
                isSens = Int(sqlite3_column_int(st, 2))
            }
        }
        let isProt = (isFav != 0 || isPin != 0) ? 1 : 0
        let lamport = try nextLamportUnlocked()
        let localSeq = try nextLocalSeqUnlocked()
        let now = Self.timestamp(Date())
        let dev = deviceId.lowercased()
        var setParts = [
            "is_sensitive=\(isSens)",
            "is_protected=\(isProt)",
            "local_seq=?",
            "payload_updated_at_ms=?",
            "prep_state=CASE WHEN prep_state='pending_content' THEN 'pending_content' ELSE 'pending_state' END",
            "prep_error=NULL",
            "updated_at=?"
        ]
        switch field {
        case .favorite: setParts.append("favorite_ver_seq=\(lamport), favorite_ver_device='\(dev)'")
        case .pinned: setParts.append("pinned_ver_seq=\(lamport), pinned_ver_device='\(dev)'")
        case .note: setParts.append("note_ver_seq=\(lamport), note_ver_device='\(dev)'")
        case .groupRef: setParts.append("group_ref_ver_seq=\(lamport), group_ref_ver_device='\(dev)'")
        case .sensitive:
            setParts.append("sensitive_ver_seq=\(lamport), sensitive_ver_device='\(dev)'")
            if isSens == 1 && !syncSensitiveEnabled {
                setParts.append("sync_eligible=0, presence_ver_seq=\(lamport), presence_ver_device='\(dev)'")
            } else if isSens == 0 {
                setParts.append("sync_eligible=1")
            }
        }
        if alsoFavorite {
            setParts.append("favorite_ver_seq=\(lamport), favorite_ver_device='\(dev)'")
        }
        try withThrowingStatement("UPDATE sync_items SET \(setParts.joined(separator: ", ")) WHERE sync_key=?;", on: writeDB) { st in
            sqlite3_bind_int64(st, 1, localSeq)
            sqlite3_bind_int64(st, 2, Self.nowMs())
            bindText(st, 3, now)
            bindText(st, 4, syncKey)
            try requireDone(st)
        }
    }

    func deleteItemByIdUnlocked(itemId: String, deviceId: String) throws {
        var syncKey: String?
        try withThrowingStatement("SELECT sync_key FROM clipboard_items WHERE id=?;", on: writeDB) { st in
            bindText(st, 1, itemId)
            if sqlite3_step(st) == SQLITE_ROW { syncKey = colText(st, 0) }
        }
        guard let syncKey else { return }
        try withThrowingStatement("DELETE FROM clipboard_items WHERE id=?;", on: writeDB) { st in
            bindText(st, 1, itemId); try requireDone(st)
        }
        let lamport = try nextLamportUnlocked()
        let localSeq = try nextLocalSeqUnlocked()
        let now = Self.timestamp(Date())
        let dev = deviceId.lowercased()
        try withThrowingStatement("""
        UPDATE sync_items SET
            item_id=NULL, is_present=0, is_protected=0,
            presence_ver_seq=?, presence_ver_device=?,
            local_seq=?, payload_updated_at_ms=?,
            prep_state='pending_state', prep_error=NULL,
            needs_blob_pull=0, updated_at=?
        WHERE sync_key=?;
        """, on: writeDB) { st in
            sqlite3_bind_int64(st, 1, lamport); bindText(st, 2, dev)
            sqlite3_bind_int64(st, 3, localSeq); sqlite3_bind_int64(st, 4, Self.nowMs())
            bindText(st, 5, now); bindText(st, 6, syncKey); try requireDone(st)
        }
    }
}
