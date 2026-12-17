import Foundation
import SQLite3

// MARK: - 来源应用、自定义分组、剪贴板 CRUD 与批量列表查询（零 N+1）

extension Database {
    func upsertApp(_ app: ClipboardAppRecord) {
        writeQueue.sync {
            let now = Self.timestamp(Date())
            try? exec("""
            INSERT INTO clipboard_apps (id,name,icon_hash,accent_start,accent_end,platform,created_at,updated_at)
            VALUES (?,?,?,?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET name=excluded.name,
              icon_hash=COALESCE(excluded.icon_hash,clipboard_apps.icon_hash),
              accent_start=excluded.accent_start, accent_end=excluded.accent_end,
              platform=excluded.platform, updated_at=excluded.updated_at;
            """, [
                .text(app.id), .text(app.name), .opt(app.iconHash),
                .text(app.accentStart), .text(app.accentEnd), .text(app.platform),
                .text(now), .text(now)
            ])
        }
    }

    func appIconHashes() -> [String] {
        readQueue.sync {
            query("SELECT DISTINCT icon_hash FROM clipboard_apps WHERE icon_hash <> ''", on: readDB) { $0.text(0) }
        }
    }

    // 只更新仍在使用该图标的应用，不改动卡片内容、排序或同步版本。
    func updateAppAccents(_ colors: [(hash: String, start: String, end: String)]) -> Bool {
        guard !colors.isEmpty else { return false }
        return writeQueue.sync {
            let now = Self.timestamp(Date())
            var changed = false
            do {
                try transaction {
                    for color in colors {
                        let count = execChanges("""
                        UPDATE clipboard_apps SET accent_start=?1, accent_end=?2, updated_at=?3
                        WHERE icon_hash=?4 AND (accent_start IS NOT ?1 OR accent_end IS NOT ?2)
                        """, [.text(color.start), .text(color.end), .text(now), .text(color.hash)])
                        if count > 0 { changed = true }
                    }
                }
                return changed
            } catch {
                return false
            }
        }
    }

    func listApps() -> [ClipboardAppRecord] {
        readQueue.sync {
            query("SELECT id,name,icon_hash,COALESCE(accent_start,'#2B8FF7'),COALESCE(accent_end,'#1B80F4'),platform FROM clipboard_apps;", on: readDB) { r in
                ClipboardAppRecord(
                    id: r.text(0), name: r.text(1), iconHash: r.optText(2),
                    accentStart: r.text(3), accentEnd: r.text(4), platform: r.text(5)
                )
            }
        }
    }

    func listGroups() -> [ClipboardGroup] {
        readQueue.sync {
            query("SELECT id,name,icon,is_hidden,sort_order FROM clipboard_groups ORDER BY sort_order,created_at,id;", on: readDB) { r in
                ClipboardGroup(id: r.text(0), name: r.text(1), icon: r.text(2), isHidden: r.bool(3), sortOrder: r.int(4))
            }
        }
    }

    func upsertGroup(_ group: ClipboardGroup) {
        writeQueue.sync {
            let now = Self.timestamp(Date())
            try? transaction {
                try exec("""
                INSERT INTO clipboard_groups (id,name,icon,is_hidden,sort_order,created_at,updated_at)
                VALUES (?,?,?,?,?,?,?)
                ON CONFLICT(id) DO UPDATE SET name=excluded.name,icon=excluded.icon,
                  is_hidden=excluded.is_hidden,sort_order=excluded.sort_order,
                  updated_at=excluded.updated_at;
                """, [
                    .text(group.id), .text(group.name), .text(group.icon),
                    .bool(group.isHidden), .int(group.sortOrder), .text(now), .text(now)
                ])
                let lamport = try nextLamportUnlocked()
                let localSeq = try nextLocalSeqUnlocked()
                let dev = localDeviceId.isEmpty ? "local" : localDeviceId
                try exec("""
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
                """, [
                    .text(group.id), .text(group.id),
                    .int64(lamport), .text(dev), .int64(lamport), .text(dev),
                    .int64(localSeq), .int64(Self.nowMs()), .text(now)
                ])
            }
        }
    }

    func deleteGroup(groupId: String) {
        writeQueue.sync {
            let now = Self.timestamp(Date())
            try? transaction {
                let affectedItemIds = try queryThrowing("SELECT id FROM clipboard_items WHERE group_id=?;", [.text(groupId)], on: writeDB) { $0.text(0) }
                for itemId in affectedItemIds {
                    try mutateItemMetadataUnlocked(itemId: itemId, field: .groupRef, deviceId: localDeviceId) {
                        try exec("UPDATE clipboard_items SET group_id=NULL,updated_by_device_id=?,meta_updated_at=? WHERE id=?;", [.text(localDeviceId), .text(now), .text(itemId)])
                    }
                }
                try exec("DELETE FROM clipboard_groups WHERE id=?;", [.text(groupId)])
                let lamport = try nextLamportUnlocked()
                let localSeq = try nextLocalSeqUnlocked()
                let dev = localDeviceId.isEmpty ? "local" : localDeviceId
                try exec("""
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
                """, [.text(groupId), .int64(lamport), .text(dev), .int64(localSeq), .int64(Self.nowMs()), .text(now)])
            }
        }
    }

    // MARK: - 剪贴板本机采集（含墓碑复活全 7 向量重置、HTML/纯文本无损升级与敏感采集态隔离）

    @discardableResult
    func insertLocalCapture(_ item: ClipboardItem, draftFiles: Bool = false) throws -> Bool {
        try validateRichContent(item)
        return try writeQueue.sync {
            var insertedNew = false
            try transaction {
                let now = Self.timestamp(item.updatedAt)
                let dev = item.contentDeviceId.lowercased()
                let lamport = try nextLamportUnlocked()
                let localSeq = try nextLocalSeqUnlocked()
                // 敏感条目在关闭敏感同步期间采集时永久置 sync_eligible=0，后续开启敏感同步绝不追溯回推
                let syncEligible = !item.isSensitive || syncSensitiveEnabled

                let existing: (id: String, syncKey: String, rich: String?)? = draftFiles
                    ? try queryOneThrowing(
                        "SELECT id,sync_key,rich_content FROM clipboard_items WHERE sync_key=? OR (kind='files' AND content_hash=?) LIMIT 1;",
                        [.text(item.syncKey), .text(item.contentHash)], on: writeDB, { ($0.text(0), $0.text(1), $0.optText(2)) }
                    )
                    : try queryOneThrowing(
                        "SELECT id,sync_key,rich_content FROM clipboard_items WHERE sync_key=? LIMIT 1;",
                        [.text(item.syncKey)], on: writeDB, { ($0.text(0), $0.text(1), $0.optText(2)) }
                    )

                if let existing {
                    let upgradeRich = (existing.rich == nil && item.richContent != nil && item.kind == .text)
                    if upgradeRich {
                        try exec(
                            "UPDATE clipboard_items SET sub_kind=?,rich_content=?,updated_at=?,use_count=use_count+1,source_revision=? WHERE id=?;",
                            [.opt(item.subKind?.rawValue), .opt(item.richContent), .text(now), .text(item.sourceRevision), .text(existing.id)]
                        )
                    } else {
                        try exec(
                            "UPDATE clipboard_items SET updated_at=?,use_count=use_count+1,source_revision=? WHERE id=?;",
                            [.text(now), .text(item.sourceRevision), .text(existing.id)]
                        )
                    }
                    try exec("""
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
                    """, [
                        .int64(lamport), .text(dev), .int64(localSeq), .int64(Self.nowMs()),
                        .bool(syncEligible), .bool(draftFiles), .text(now), .text(existing.syncKey)
                    ])
                    return
                }

                try insertClipboardItemRowUnlocked(item)
                let prepState = draftFiles ? "pending_content" : "pending_state"
                let localState = item.kind == .files ? "external" : "managed"
                let policy = (item.kind == .text || (autoUploadThresholdBytes > 0 && item.sizeBytes <= autoUploadThresholdBytes)) ? "auto" : "defer"
                let isProt = item.isPinned || item.isFavorite
                var params: [SQLValue] = [.text(item.syncKey), .text(item.id), .bool(item.isSensitive), .bool(isProt)]
                for _ in 0..<7 { params.append(.int64(lamport)); params.append(.text(dev)) }
                params.append(contentsOf: [
                    .int64(localSeq), .int64(Self.nowMs()), .text(prepState),
                    .bool(syncEligible), .text(policy), .text(localState), .text(now)
                ])
                try exec("""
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
                    item_id=excluded.item_id, origin='local', is_present=1,
                    is_sensitive=excluded.is_sensitive, is_protected=excluded.is_protected,
                    sync_eligible=excluded.sync_eligible,
                    content_ver_seq=excluded.content_ver_seq, content_ver_device=excluded.content_ver_device,
                    presence_ver_seq=excluded.presence_ver_seq, presence_ver_device=excluded.presence_ver_device,
                    favorite_ver_seq=excluded.favorite_ver_seq, favorite_ver_device=excluded.favorite_ver_device,
                    pinned_ver_seq=excluded.pinned_ver_seq, pinned_ver_device=excluded.pinned_ver_device,
                    note_ver_seq=excluded.note_ver_seq, note_ver_device=excluded.note_ver_device,
                    group_ref_ver_seq=excluded.group_ref_ver_seq, group_ref_ver_device=excluded.group_ref_ver_device,
                    sensitive_ver_seq=excluded.sensitive_ver_seq, sensitive_ver_device=excluded.sensitive_ver_device,
                    local_seq=excluded.local_seq, payload_updated_at_ms=excluded.payload_updated_at_ms,
                    prep_state=excluded.prep_state, prep_error=NULL,
                    cloud_blob_policy=excluded.cloud_blob_policy, local_state=excluded.local_state,
                    needs_blob_pull=0, updated_at=excluded.updated_at;
                """, params)
                insertedNew = true
            }
            return insertedNew
        }
    }

    /// 两阶段文件定型：将快速草稿 UUIDv7 单事务原子升级/合并为确定性 UUIDv5 sync_key，并登记单 Blob 分块哈希清单。
    func finalizeDraftFilesItem(
        draftSyncKey: String,
        finalSyncKey: String,
        contentHash: String,
        totalBytes: Int64,
        blob: StoredSyncBlob,
        keys: DerivedKeys
    ) throws -> String {
        try writeQueue.sync {
            try transaction {
                let now = Self.timestamp(Date())
                let finalItemKey = SyncCrypto.itemKey(syncKey: finalSyncKey, itemKeySecret: keys.itemKeySecret)
                let policy = (autoUploadThresholdBytes > 0 && blob.plaintextBytes <= autoUploadThresholdBytes) ? "auto" : "defer"

                if draftSyncKey != finalSyncKey {
                    if let existingLiveId = try queryOneThrowing("SELECT id FROM clipboard_items WHERE sync_key=? LIMIT 1;", [.text(finalSyncKey)], on: writeDB, { $0.text(0) }) {
                        try exec("DELETE FROM clipboard_items WHERE sync_key=?;", [.text(draftSyncKey)])
                        try exec("DELETE FROM sync_items WHERE sync_key=?;", [.text(draftSyncKey)])
                        let lamport = try nextLamportUnlocked()
                        let localSeq = try nextLocalSeqUnlocked()
                        try exec("UPDATE clipboard_items SET updated_at=?,use_count=use_count+1,size_bytes=? WHERE id=?;", [.text(now), .int64(totalBytes), .text(existingLiveId)])
                        try exec("""
                        UPDATE sync_items SET
                            item_key=?, content_ver_seq=?, content_ver_device=?, local_seq=?,
                            payload_updated_at_ms=?, prep_state='pending_state', prep_error=NULL,
                            cloud_blob_policy=CASE WHEN cloud_blob_policy='requested' THEN 'requested' ELSE ? END, updated_at=?
                        WHERE sync_key=?;
                        """, [.text(finalItemKey), .int64(lamport), .text(localDeviceId), .int64(localSeq), .int64(Self.nowMs()), .text(policy), .text(now), .text(finalSyncKey)])
                    } else {
                        // 保留草稿上的可选 Blob 与旧墓碑的 hub_rev，并分配最新 Lamport 重置全 7 向量防复活回退
                        let draftOptionalBlobs = loadBlobsUnlocked(syncKey: draftSyncKey, on: writeDB).filter(\.optional)
                        let oldHubRev = try queryOneThrowing("SELECT hub_rev FROM sync_items WHERE sync_key=? LIMIT 1;", [.text(finalSyncKey)], on: writeDB, { $0.int64(0) }) ?? 0
                        let lamport = try nextLamportUnlocked()
                        let localSeq = try nextLocalSeqUnlocked()
                        let dev = localDeviceId.isEmpty ? "local" : localDeviceId
                        try exec("DELETE FROM sync_items WHERE sync_key=? AND is_present=0;", [.text(finalSyncKey)])
                        var params: [SQLValue] = [.text(finalSyncKey), .text(finalItemKey)]
                        for _ in 0..<7 { params.append(.int64(lamport)); params.append(.text(dev)) }
                        params.append(contentsOf: [
                            .int64(localSeq), .int64(oldHubRev), .int64(Self.nowMs()),
                            .text(policy), .text(blob.isZip ? "managed" : "external"),
                            .text(now), .text(draftSyncKey)
                        ])
                        try exec("""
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
                        """, params)
                        for opt in draftOptionalBlobs {
                            try upsertSyncBlobUnlocked(opt, syncKey: finalSyncKey, authoritativeCloud: false, now: now)
                        }
                        try exec("DELETE FROM sync_items WHERE sync_key=?;", [.text(draftSyncKey)])
                        try exec("UPDATE clipboard_items SET sync_key=?,content_hash=?,size_bytes=? WHERE sync_key=?;", [.text(finalSyncKey), .text(contentHash), .int64(totalBytes), .text(draftSyncKey)])
                    }
                } else {
                    try exec("UPDATE clipboard_items SET content_hash=?,size_bytes=? WHERE sync_key=?;", [.text(contentHash), .int64(totalBytes), .text(finalSyncKey)])
                    try exec("""
                    UPDATE sync_items SET item_key=?,prep_state='pending_state',prep_error=NULL,cloud_blob_policy=?,local_state=?,updated_at=?
                    WHERE sync_key=?;
                    """, [.text(finalItemKey), .text(policy), .text(blob.isZip ? "managed" : "external"), .text(now), .text(finalSyncKey)])
                }
                try upsertSyncBlobUnlocked(blob, syncKey: finalSyncKey, authoritativeCloud: false, now: now)
                try pruneUnreferencedBlobsUnlocked()
            }
            return finalSyncKey
        }
    }

    func registerLocalBlob(syncKey: String, blob: StoredSyncBlob) throws {
        try writeQueue.sync {
            try transaction {
                let now = Self.timestamp(Date())
                try upsertSyncBlobUnlocked(blob, syncKey: syncKey, authoritativeCloud: false, now: now)
                // 防撕裂守卫：若条目已提前密封为 ready，挂接新 Blob 后同事务推进 local_seq 并置回 pending_state 重封
                let wasReady = queryOne("SELECT 1 FROM sync_items WHERE sync_key=? AND prep_state='ready' LIMIT 1;", [.text(syncKey)], on: writeDB) { _ in true } ?? false
                if wasReady {
                    let nextSeq = try nextLocalSeqUnlocked()
                    try exec(
                        "UPDATE sync_items SET local_seq=?, payload_updated_at_ms=?, prep_state='pending_state', prep_error=NULL, updated_at=? WHERE sync_key=?;",
                        [.int64(nextSeq), .int64(Self.nowMs()), .text(now), .text(syncKey)]
                    )
                }
            }
        }
    }

    // MARK: - 主列表查询与 FTS5 trigram 搜索（单页 1 次批量查 sync_item_targets，彻底消除 N+1）

    private func buildItemFilterSQL(
        tab: ClipboardFilterTab,
        groupId: String?,
        sourceAppId: String?,
        keyword: String
    ) -> (whereClause: String, params: [SQLValue]) {
        var clauses: [String] = []
        var params: [SQLValue] = []
        switch tab {
        case .all: break
        case .text: clauses.append("i.kind='text'")
        case .image: clauses.append("i.kind='image'")
        case .files: clauses.append("i.kind='files'")
        case .favorite: clauses.append("i.is_favorite=1")
        }
        if let groupId, !groupId.isEmpty { clauses.append("i.group_id=?"); params.append(.text(groupId)) }
        if let sourceAppId, !sourceAppId.isEmpty { clauses.append("i.source_app_id=?"); params.append(.text(sourceAppId)) }

        let tokens = keyword.split(whereSeparator: \Character.isWhitespace).map(String.init)
        if !tokens.isEmpty {
            if tokens.contains(where: { $0.unicodeScalars.count < 3 }) {
                for token in tokens {
                    clauses.append("(COALESCE(i.search_text,'') LIKE ? ESCAPE '\\' OR COALESCE(i.note,'') LIKE ? ESCAPE '\\' OR COALESCE(i.summary,'') LIKE ? ESCAPE '\\')")
                    let pattern = SQLValue.text("%\(Self.escapeLike(token))%")
                    params.append(contentsOf: [pattern, pattern, pattern])
                }
            } else {
                clauses.append("i.sync_key IN (SELECT sync_key FROM clipboard_items_fts WHERE clipboard_items_fts MATCH ?)")
                let matchExpr = tokens.map { "\"\($0.replacingOccurrences(of: "\"", with: "\"\""))\"" }.joined(separator: " ")
                params.append(.text(matchExpr))
            }
        }
        return (clauses.isEmpty ? "" : "WHERE \(clauses.joined(separator: " AND "))", params)
    }

    func queryItems(
        tab: ClipboardFilterTab,
        groupId: String?,
        sourceAppId: String? = nil,
        keyword: String,
        sort: ClipboardSort,
        limit: Int = 80,
        onlinePeerIds: Set<String> = []
    ) -> [ClipboardItem] {
        readQueue.sync {
            let filter = buildItemFilterSQL(tab: tab, groupId: groupId, sourceAppId: sourceAppId, keyword: keyword)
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
            \(filter.whereClause)
            ORDER BY \(order)
            LIMIT \(max(1, limit));
            """

            var localSeqBySyncKey: [String: Int64] = [:]
            var items = query(sql, filter.params, on: readDB) { r -> ClipboardItem in
                let syncKey = r.text(1)
                let localSeq = r.int64(40)
                let hubHasTargetRow = !r.isNull(45)
                let hubPushedSeq = hubHasTargetRow ? r.int64(45) : -1
                localSeqBySyncKey[syncKey] = localSeq
                return ClipboardItem(
                    id: r.text(0), syncKey: syncKey,
                    kind: ClipboardKind(rawValue: r.text(2)) ?? .text,
                    subKind: r.optText(3).flatMap(ClipboardSubKind.init(rawValue:)),
                    groupId: r.optText(4), sourceAppId: r.optText(5),
                    sourceAppName: r.optText(6), sourceAppIconHash: r.optText(7),
                    sourceAppAccentStart: r.text(8), sourceAppAccentEnd: r.text(9),
                    sourceRevision: r.text(10), contentDeviceId: r.text(11),
                    contentDeviceName: r.text(12), updatedByDeviceId: r.text(13),
                    content: r.text(14), richContent: nil, contentHash: r.text(15),
                    perceptualHash: r.optText(16), summary: r.text(17),
                    textCharCount: r.int(18), searchText: nil,
                    fileTypes: r.optText(19), sizeBytes: r.int64(20),
                    width: r.optInt(21), height: r.optInt(22),
                    thumbnailFile: r.optText(23), useCount: r.int(24),
                    isFavorite: r.bool(25), isPinned: r.bool(26), isSensitive: r.bool(27),
                    note: r.optText(28), remoteFileState: r.optText(29), platform: r.text(30),
                    createdAt: Self.date(r.text(31)), updatedAt: Self.date(r.text(32)),
                    metaUpdatedAt: Self.date(r.text(33)),
                    syncFacts: SyncItemFacts(
                        prepState: r.text(34), prepError: r.optText(35),
                        origin: r.text(36), syncEligible: r.bool(37),
                        cloudBlobPolicy: r.text(38), localState: r.text(39),
                        hasRequiredBlob: r.bool(41), localAvailable: r.bool(42),
                        cloudBlobAvailable: r.bool(43),
                        hubConfirmedContent: r.text(44),
                        hubPushedUpToDate: hubHasTargetRow && hubPushedSeq >= localSeq,
                        hubLastError: r.optText(46)
                    )
                )
            }

            guard !items.isEmpty else { return items }
            let remoteUndownloadedKeys = Set(
                items.filter { $0.syncFacts.origin == "remote" && $0.syncFacts.hasRequiredBlob && !$0.syncFacts.localAvailable }
                    .map(\.syncKey)
            )
            let lanSummaries = batchLoadLANTargetSummariesReadUnlocked(
                syncKeys: items.map(\.syncKey),
                localSeqBySyncKey: localSeqBySyncKey,
                remoteUndownloadedKeys: remoteUndownloadedKeys,
                onlinePeerIds: onlinePeerIds
            )
            for idx in items.indices {
                if let fact = lanSummaries[items[idx].syncKey] {
                    items[idx].syncFacts.lanConfirmedContent = fact.bestConfirmed
                    items[idx].syncFacts.lanPushedUpToDate = fact.pushedUpToDate
                    items[idx].syncFacts.lanLastError = fact.lastError
                }
            }
            return items
        }
    }

    private func batchLoadLANTargetSummariesReadUnlocked(
        syncKeys: [String],
        localSeqBySyncKey: [String: Int64],
        remoteUndownloadedKeys: Set<String>,
        onlinePeerIds: Set<String>
    ) -> [String: (bestConfirmed: String, pushedUpToDate: Bool, lastError: String?)] {
        guard !syncKeys.isEmpty else { return [:] }
        var rowsByKey: [String: [(peerId: String, confirmed: String, pushedSeq: Int64, err: String?)]] = [:]
        let placeholders = Array(repeating: "?", count: syncKeys.count).joined(separator: ",")
        let sql = """
        SELECT t.sync_key, t.target_id, t.confirmed_content, t.pushed_local_seq, t.last_error
        FROM sync_item_targets t
        LEFT JOIN sync_removed_peers r ON r.device_id = SUBSTR(t.target_id, 6)
        WHERE t.sync_key IN (\(placeholders))
          AND t.target_id LIKE 'peer:%'
          AND (r.removed_at_ms IS NULL OR (r.restored_at_ms IS NOT NULL AND r.restored_at_ms >= r.removed_at_ms));
        """
        for row in query(sql, syncKeys.map(SQLValue.text), on: readDB, { r in
            (r.text(0), String(r.text(1).dropFirst(5)), r.text(2), r.int64(3), r.optText(4))
        }) {
            rowsByKey[row.0, default: []].append((row.1, row.2, row.3, row.4))
        }
        func rank(_ c: String) -> Int {
            switch c { case "complete": 2; case "metadata": 1; default: 0 }
        }
        let normalizedOnline = Set(onlinePeerIds.map { $0.lowercased() })
        var out: [String: (String, Bool, String?)] = [:]
        out.reserveCapacity(syncKeys.count)
        for sk in syncKeys {
            let rows = rowsByKey[sk] ?? []
            let localSeq = localSeqBySyncKey[sk] ?? 0
            // 远端未下载大文件仅检查当前在线对端持源情况，确保可下载蓝态真实有效
            if remoteUndownloadedKeys.contains(sk) {
                let onlineRows = rows.filter { normalizedOnline.contains($0.peerId.lowercased()) }
                let best = onlineRows.max(by: { rank($0.confirmed) < rank($1.confirmed) })?.confirmed ?? "none"
                let err = onlineRows.compactMap(\.err).first
                out[sk] = (best, false, err)
            } else if rows.contains(where: { $0.confirmed == "complete" && $0.pushedSeq >= localSeq }) {
                // 单条事实 ANY 聚合：任一未撤销对端已确认 complete 且追平 localSeq 即常绿
                out[sk] = ("complete", true, nil)
            } else {
                let best = rows.max(by: { rank($0.confirmed) < rank($1.confirmed) })?.confirmed ?? "none"
                let anyPushed = rows.contains { $0.pushedSeq >= localSeq }
                let err = rows.filter { normalizedOnline.contains($0.peerId.lowercased()) }.compactMap(\.err).first
                out[sk] = (best, anyPushed, err)
            }
        }
        return out
    }

    func countItems(tab: ClipboardFilterTab, groupId: String?, sourceAppId: String?, keyword: String) -> Int {
        readQueue.sync {
            let filter = buildItemFilterSQL(tab: tab, groupId: groupId, sourceAppId: sourceAppId, keyword: keyword)
            return queryOne("SELECT COUNT(*) FROM clipboard_items i \(filter.whereClause);", filter.params, on: readDB) { $0.int(0) } ?? 0
        }
    }

    func fetchFullContent(itemId: String) -> String? {
        fetchTextPayload(itemId: itemId)?.plainText
    }

    func fetchTextPayload(itemId: String) -> StoredTextPayload? {
        readQueue.sync {
            queryOne("SELECT content,rich_content,sub_kind FROM clipboard_items WHERE id=? LIMIT 1;", [.text(itemId)], on: readDB) { r in
                StoredTextPayload(
                    plainText: r.text(0), richContent: r.optText(1),
                    subKind: r.optText(2).flatMap(ClipboardSubKind.init(rawValue:))
                )
            }
        }
    }

    func updateThumbnail(
        syncKey: String,
        sourceRevision: String,
        width: Int,
        height: Int,
        thumbnailFile: String?,
        perceptualHash: String?
    ) -> Bool {
        writeQueue.sync {
            execChanges(
                "UPDATE clipboard_items SET width=?,height=?,thumbnail_file=?,perceptual_hash=? WHERE sync_key=? AND source_revision=?;",
                [.int(width), .int(height), .opt(thumbnailFile), .opt(perceptualHash), .text(syncKey), .text(sourceRevision)]
            ) > 0
        }
    }

    // MARK: - 元数据修改与物理删除（不刷新 updated_at，仅推进对应 CRDT 向量）

    enum CRDTField { case favorite, pinned, note, groupRef }

    func toggleFavorite(itemId: String, deviceId: String) {
        writeQueue.sync {
            let now = Self.timestamp(Date())
            try? transaction {
                try mutateItemMetadataUnlocked(itemId: itemId, field: .favorite, deviceId: deviceId) {
                    try exec("UPDATE clipboard_items SET is_favorite=1-is_favorite,updated_by_device_id=?,meta_updated_at=? WHERE id=?;", [.text(deviceId), .text(now), .text(itemId)])
                }
            }
        }
    }

    func togglePinned(itemId: String, deviceId: String) {
        writeQueue.sync {
            let now = Self.timestamp(Date())
            try? transaction {
                try mutateItemMetadataUnlocked(itemId: itemId, field: .pinned, deviceId: deviceId) {
                    try exec("UPDATE clipboard_items SET is_pinned=1-is_pinned,updated_by_device_id=?,meta_updated_at=? WHERE id=?;", [.text(deviceId), .text(now), .text(itemId)])
                }
            }
        }
    }

    func assignItemToGroup(itemId: String, groupId: String?, deviceId: String) {
        writeQueue.sync {
            let now = Self.timestamp(Date())
            try? transaction {
                try mutateItemMetadataUnlocked(itemId: itemId, field: .groupRef, deviceId: deviceId) {
                    try exec("UPDATE clipboard_items SET group_id=?,updated_by_device_id=?,meta_updated_at=? WHERE id=?;", [.opt(groupId), .text(deviceId), .text(now), .text(itemId)])
                }
            }
        }
    }

    func updateNote(itemId: String, note: String?, deviceId: String, autoFavorite: Bool = false) {
        let shouldFavorite = autoFavorite && !(note?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        writeQueue.sync {
            let now = Self.timestamp(Date())
            try? transaction {
                try mutateItemMetadataUnlocked(itemId: itemId, field: .note, alsoFavorite: shouldFavorite, deviceId: deviceId) {
                    let sql = shouldFavorite
                        ? "UPDATE clipboard_items SET note=?,is_favorite=1,updated_by_device_id=?,meta_updated_at=? WHERE id=?;"
                        : "UPDATE clipboard_items SET note=?,updated_by_device_id=?,meta_updated_at=? WHERE id=?;"
                    try exec(sql, [.opt(note), .text(deviceId), .text(now), .text(itemId)])
                }
            }
        }
    }

    /// 物理移除 clipboard_items 行，同时在 sync_items 写入墓碑（is_present=0, item_id=NULL）推动跨端删除。
    func softDelete(itemId: String, deviceId: String) {
        writeQueue.sync {
            try? transaction {
                try deleteItemByIdUnlocked(itemId: itemId, deviceId: deviceId)
            }
            cleanupOrphanedManagedFilesUnlocked()
        }
    }

    func markReused(itemId: String, updateTimestamp: Bool = true) {
        writeQueue.sync {
            let now = Self.timestamp(Date())
            try? transaction {
                // 未开启「复制/粘贴后移至最前」时仅自增本地使用次数，不触发跨端重封同步
                if !updateTimestamp {
                    try exec("UPDATE clipboard_items SET use_count=use_count+1 WHERE id=?;", [.text(itemId)])
                    return
                }
                guard let syncKey = try queryOneThrowing("SELECT sync_key FROM clipboard_items WHERE id=?;", [.text(itemId)], on: writeDB, { $0.text(0) }) else { return }
                let rev = SyncCrypto.uuidV7()
                let dev = localDeviceId.isEmpty ? "local" : localDeviceId
                try exec(
                    "UPDATE clipboard_items SET use_count=use_count+1,updated_at=?,updated_by_device_id=?,source_revision=? WHERE id=?;",
                    [.text(now), .text(dev), .text(rev), .text(itemId)]
                )
                let lamport = try nextLamportUnlocked()
                let localSeq = try nextLocalSeqUnlocked()
                try exec("""
                UPDATE sync_items SET
                    content_ver_seq=?, content_ver_device=?, local_seq=?, payload_updated_at_ms=?,
                    prep_state=CASE WHEN prep_state='pending_content' THEN 'pending_content' ELSE 'pending_state' END,
                    prep_error=NULL, updated_at=?
                WHERE sync_key=?;
                """, [.int64(lamport), .text(dev), .int64(localSeq), .int64(Self.nowMs()), .text(now), .text(syncKey)])
            }
        }
    }

    func clearItems(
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
                let ids = try queryThrowing("SELECT id FROM clipboard_items \(whereClause);", on: writeDB) { $0.text(0) }
                for id in ids {
                    try deleteItemByIdUnlocked(itemId: id, deviceId: deviceId)
                }
            }
            cleanupOrphanedManagedFilesUnlocked()
        }
    }

    func mutateItemMetadataUnlocked(itemId: String, field: CRDTField, alsoFavorite: Bool = false, deviceId: String, body: () throws -> Void) throws {
        guard let syncKey = try queryOneThrowing("SELECT sync_key FROM clipboard_items WHERE id=?;", [.text(itemId)], on: writeDB, { $0.text(0) }) else { return }
        try body()
        let flags = try queryOneThrowing("SELECT is_favorite,is_pinned,is_sensitive FROM clipboard_items WHERE id=?;", [.text(itemId)], on: writeDB) {
            ($0.bool(0), $0.bool(1), $0.bool(2))
        } ?? (false, false, false)
        let isProt = flags.0 || flags.1
        let lamport = try nextLamportUnlocked()
        let localSeq = try nextLocalSeqUnlocked()
        let now = Self.timestamp(Date())
        let dev = deviceId.lowercased()
        let fieldPrefix: String
        switch field {
        case .favorite: fieldPrefix = "favorite"
        case .pinned: fieldPrefix = "pinned"
        case .note: fieldPrefix = "note"
        case .groupRef: fieldPrefix = "group_ref"
        }
        var setParts = [
            "is_sensitive=?", "is_protected=?", "local_seq=?", "payload_updated_at_ms=?",
            "prep_state=CASE WHEN prep_state='pending_content' THEN 'pending_content' ELSE 'pending_state' END",
            "prep_error=NULL", "updated_at=?",
            "\(fieldPrefix)_ver_seq=?", "\(fieldPrefix)_ver_device=?"
        ]
        var params: [SQLValue] = [
            .bool(flags.2), .bool(isProt), .int64(localSeq), .int64(Self.nowMs()),
            .text(now), .int64(lamport), .text(dev)
        ]
        if alsoFavorite {
            setParts.append("favorite_ver_seq=?, favorite_ver_device=?")
            params.append(contentsOf: [.int64(lamport), .text(dev)])
        }
        params.append(.text(syncKey))
        try exec("UPDATE sync_items SET \(setParts.joined(separator: ", ")) WHERE sync_key=?;", params)
    }

    func deleteItemByIdUnlocked(itemId: String, deviceId: String) throws {
        guard let syncKey = try queryOneThrowing("SELECT sync_key FROM clipboard_items WHERE id=?;", [.text(itemId)], on: writeDB, { $0.text(0) }) else { return }
        try exec("DELETE FROM clipboard_items WHERE id=?;", [.text(itemId)])
        let lamport = try nextLamportUnlocked()
        let localSeq = try nextLocalSeqUnlocked()
        try exec("""
        UPDATE sync_items SET
            item_id=NULL, is_present=0, is_protected=0,
            presence_ver_seq=?, presence_ver_device=?,
            local_seq=?, payload_updated_at_ms=?,
            prep_state='pending_state', prep_error=NULL,
            needs_blob_pull=0, updated_at=?
        WHERE sync_key=?;
        """, [.int64(lamport), .text(deviceId.lowercased()), .int64(localSeq), .int64(Self.nowMs()), .text(Self.timestamp(Date())), .text(syncKey)])
    }
}
